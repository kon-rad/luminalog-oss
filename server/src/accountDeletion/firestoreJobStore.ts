import type { Firestore } from 'firebase-admin/firestore'
import type { DeletionJob, DeletionStore } from './job'

/** UID-keyed jobs and markers are server-only. Never delete the marker as part
 * of account cleanup: delayed billing events must remain unable to recreate data. */
export class FirestoreDeletionJobStore implements DeletionStore {
  constructor(private readonly db: Firestore) {}
  async get(uid: string): Promise<DeletionJob | null> {
    const snap = await this.db.collection('accountDeletionJobs').doc(uid).get()
    return snap.exists ? snap.data() as DeletionJob : null
  }
  async getByReceipt(hash: string, nowMs: number): Promise<DeletionJob | null> {
    if (!/^[a-f0-9]{64}$/.test(hash)) return null
    const receipt = await this.db.collection('accountDeletionReceipts').doc(hash).get()
    const data = receipt.data()
    if (!data || typeof data.uid !== 'string' || typeof data.expiresAtMs !== 'number' || data.expiresAtMs <= nowMs) return null
    const job = await this.get(data.uid)
    return job
  }
  async start(uid: string, nowMs: number, receiptHash: string): Promise<DeletionJob> {
    if (!uid || uid.includes('/') || !/^[a-f0-9]{64}$/.test(receiptHash)) throw new Error('Invalid deletion request')
    const marker = this.db.collection('accountDeletionMarkers').doc(uid)
    const ref = this.db.collection('accountDeletionJobs').doc(uid)
    const receipt = this.db.collection('accountDeletionReceipts').doc(receiptHash)
    return this.db.runTransaction(async tx => {
      const [existing, marked] = await Promise.all([tx.get(ref), tx.get(marker)])
      // A mismatched job/marker is corrupt state. Never accept, recreate, or
      // silently remove a fence: an operator must reconcile it safely.
      if (existing.exists !== marked.exists) throw new Error('Deletion marker and job are inconsistent')
      const old = existing.exists ? existing.data() as DeletionJob : null
      const job: DeletionJob = old
        ?? { uid, step: 0, state: 'pending', requestedAtMs: nowMs, nextAttemptMs: nowMs, attempts: 0 }
      if (!old) tx.create(marker, { status: 'deleting', requestedAtMs: nowMs })
      tx.set(ref, job)
      tx.create(receipt, { uid, expiresAtMs: nowMs + 90 * 24 * 60 * 60 * 1000 })
      return job
    })
  }
  async claim(uid: string, leaseId: string, nowMs: number, leaseMs: number): Promise<DeletionJob | null> {
    const ref = this.db.collection('accountDeletionJobs').doc(uid)
    return this.db.runTransaction(async tx => {
      const doc = await tx.get(ref)
      if (!doc.exists) return null
      const job = doc.data() as DeletionJob
      if (job.state === 'completed' || job.nextAttemptMs > nowMs || (job.leaseUntilMs ?? 0) > nowMs) return null
      tx.update(ref, { state: 'running', leaseId, leaseUntilMs: nowMs + leaseMs, nextAttemptMs: nowMs + leaseMs })
      return { ...job, state: 'running', leaseId, leaseUntilMs: nowMs + leaseMs, nextAttemptMs: nowMs + leaseMs }
    })
  }
  async updateClaimed(uid: string, leaseId: string, changes: Partial<DeletionJob>): Promise<boolean> {
    const ref = this.db.collection('accountDeletionJobs').doc(uid)
    const marker = this.db.collection('accountDeletionMarkers').doc(uid)
    return this.db.runTransaction(async tx => {
      const doc = await tx.get(ref)
      if (!doc.exists || doc.data()?.leaseId !== leaseId) return false
      tx.update(ref, changes)
      if (changes.state === 'completed') tx.update(marker, { status: 'deleted', completedAtMs: Date.now() })
      return true
    })
  }
}
