import { describe, expect, it, vi } from 'vitest'
import { deletionSteps, runDeletionStep, UPLOAD_WINDOW_MS, type DeletionActions, type DeletionJob, type DeletionStore } from './job'

class Store implements DeletionStore {
  job: DeletionJob | null = null
  async get(uid: string) { return this.job?.uid === uid ? this.job : null }
  async getByReceipt() { return null }
  async start(uid: string, nowMs: number, _receiptHash: string) {
    return this.job ??= { uid, step: 0, state: 'pending', requestedAtMs: nowMs, nextAttemptMs: nowMs, attempts: 0 }
  }
  async claim(uid: string, leaseId: string, nowMs: number, leaseMs: number) {
    if (!this.job || this.job.uid !== uid || this.job.state === 'completed' || this.job.nextAttemptMs > nowMs || (this.job.leaseUntilMs ?? 0) > nowMs) return null
    this.job = { ...this.job, state: 'running', leaseId, leaseUntilMs: nowMs + leaseMs }
    return { ...this.job }
  }
  async updateClaimed(uid: string, leaseId: string, changes: Partial<DeletionJob>) {
    if (!this.job || this.job.uid !== uid || this.job.leaseId !== leaseId) return false
    this.job = { ...this.job, ...changes }
    return true
  }
}
const actions = () => ({
  mark_revenuecat: vi.fn(async () => {}), delete_firestore: vi.fn(async () => {}),
  delete_vectors: vi.fn(async () => {}), delete_media: vi.fn(async () => {}),
  final_media_sweep: vi.fn(async () => {}), verify_stores: vi.fn(async () => {}),
  delete_auth: vi.fn(async () => {}),
} satisfies DeletionActions)

describe('durable account deletion job', () => {
  it('runs each step once, waits for signed URLs and deletes auth last', async () => {
    const store = new Store(), calls = actions(), start = 1000
    await store.start('alice', start, 'a'.repeat(64))
    for (let n = 0; n < 4; n++) expect(await runDeletionStep(store, calls, 'alice', `lease${n}`, start)).toBe('advanced')
    expect(await runDeletionStep(store, calls, 'alice', 'wait', start)).toBe('waiting')
    expect(calls.delete_auth).not.toHaveBeenCalled()
    expect(await runDeletionStep(store, calls, 'alice', 'early', start + 1)).toBe('not_due')
    const later = start + UPLOAD_WINDOW_MS
    expect(UPLOAD_WINDOW_MS).toBeGreaterThan(60 * 60 * 1000)
    expect(await runDeletionStep(store, calls, 'alice', 'almost', later - 1)).toBe('not_due')
    expect(calls.delete_auth).not.toHaveBeenCalled()
    expect(await runDeletionStep(store, calls, 'alice', 'resume', later)).toBe('advanced')
    for (let n = 0; n < 2; n++) expect(await runDeletionStep(store, calls, 'alice', `finish${n}`, later)).toBe('advanced')
    expect(await runDeletionStep(store, calls, 'alice', 'auth', later)).toBe('completed')
    expect(store.job?.step).toBe(deletionSteps.length)
    expect(calls.delete_auth).toHaveBeenCalledOnce()
  })
  it('retries a failed step without leaking its provider error or deleting auth', async () => {
    const store = new Store(), calls = actions()
    await store.start('alice', 0, 'a'.repeat(64))
    calls.mark_revenuecat.mockRejectedValueOnce(new Error('private customer data'))
    expect(await runDeletionStep(store, calls, 'alice', 'first', 0)).toBe('failed')
    expect(store.job?.lastError).toBe('step_failed:mark_revenuecat')
    expect(await runDeletionStep(store, calls, 'alice', 'early', 1)).toBe('not_due')
    expect(await runDeletionStep(store, calls, 'alice', 'retry', 2000)).toBe('advanced')
    expect(calls.delete_auth).not.toHaveBeenCalled()
  })
  it('recovers from a crashed worker after lease expiry', async () => {
    const store = new Store(), calls = actions()
    await store.start('alice', 0, 'a'.repeat(64))
    await store.claim('alice', 'crashed', 0, 100)
    expect(await runDeletionStep(store, calls, 'alice', 'other', 99)).toBe('not_due')
    expect(await runDeletionStep(store, calls, 'alice', 'other', 100)).toBe('advanced')
    expect(await store.updateClaimed('alice', 'crashed', { state: 'completed' })).toBe(false)
  })
})
