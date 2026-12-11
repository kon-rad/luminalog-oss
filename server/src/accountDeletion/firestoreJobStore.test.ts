import { describe, expect, it, vi } from 'vitest'
import { FirestoreDeletionJobStore } from './firestoreJobStore'

function fixture(jobExists: boolean, markerExists: boolean) {
  const job = { uid: 'alice', step: 0, state: 'pending', requestedAtMs: 1, nextAttemptMs: 1, attempts: 0 }
  const writes: Array<{ type: string; path: string }> = []
  const tx = {
    get: vi.fn(async (ref: {path: string}) => ref.path.startsWith('accountDeletionJobs/')
      ? { exists: jobExists, data: () => job }
      : { exists: markerExists, data: () => ({ status: 'deleting' }) }),
    set: vi.fn((ref: {path: string}) => writes.push({ type: 'set', path: ref.path })),
    create: vi.fn((ref: {path: string}) => writes.push({ type: 'create', path: ref.path })),
  }
  const db: any = {
    collection: (name: string) => ({ doc: (id: string) => ({ path: `${name}/${id}` }) }),
    runTransaction: async (fn: (tx: unknown) => Promise<unknown>) => fn(tx),
  }
  return { store: new FirestoreDeletionJobStore(db), writes }
}
const hash = 'a'.repeat(64)
describe('deletion job and marker invariant', () => {
  it.each([[true, false], [false, true]])('fails closed for job=%s marker=%s without writes', async (job, marker) => {
    const { store, writes } = fixture(job, marker)
    await expect(store.start('alice', 123, hash)).rejects.toThrow('inconsistent')
    expect(writes).toEqual([])
  })
  it('creates job and marker atomically when neither exists', async () => {
    const { store, writes } = fixture(false, false)
    expect((await store.start('alice', 123, hash)).state).toBe('pending')
    expect(writes).toEqual(expect.arrayContaining([
      { type: 'create', path: 'accountDeletionMarkers/alice' },
      { type: 'set', path: 'accountDeletionJobs/alice' },
      { type: 'create', path: `accountDeletionReceipts/${hash}` },
    ]))
  })
  it('returns an existing job and issues a new status receipt when both exist', async () => {
    const { store, writes } = fixture(true, true)
    expect((await store.start('alice', 123, hash)).state).toBe('pending')
    expect(writes.find(write => write.path === 'accountDeletionMarkers/alice')).toBeUndefined()
    expect(writes).toContainEqual({ type: 'create', path: `accountDeletionReceipts/${hash}` })
  })
})
