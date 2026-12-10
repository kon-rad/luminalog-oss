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
  async start(uid: string, nowMs: number): Promise<DeletionJob> {
    if (!uid || uid.includes('/')) throw new Error('Invalid UID')
    const marker = this.db.collection('accountDeletionMarkers').doc(uid)
    const ref = this.db.collection('accountDeletionJobs').doc(uid)
    return this.db.runTransaction(async tx => {
      const [existing, marked] = await Promise.all([tx.get(ref), tx.get(marker)])
      if (existing.exists) return existing.data() as DeletionJob
      // A marker without a job must be handled by an operator, never silently reset.
      if (marked.exists) throw new Error('Deletion marker already exists without job')
      const job: DeletionJob = { uid, step: 0, state: 'pending', requestedAtMs: nowMs, nextAttemptMs: nowMs, attempts: 0 }
      tx.create(marker, { status: 'deleting', requestedAtMs: nowMs })
      tx.create(ref, job)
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
      tx.update(ref, { state: 'running', leaseId, leaseUntilMs: nowMs + leaseMs })
      return { ...job, state: 'running', leaseId, leaseUntilMs: nowMs + leaseMs }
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
