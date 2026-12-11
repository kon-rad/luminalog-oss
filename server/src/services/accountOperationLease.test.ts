import { describe, expect, it, vi } from 'vitest'
import { withAccountOperation } from './accountOperationLease'

function fixture(deleting = false) {
  const operations = new Map<string, unknown>()
  const operation = { delete: vi.fn(async () => { operations.clear() }) }
  const db: any = {
    collection: (name: string) => ({ doc: (_uid: string) => name === 'accountDeletionMarkers'
      ? { marker: true }
      : { collection: () => ({ doc: () => operation }) } }),
    runTransaction: (fn: any) => fn({
      get: async () => ({ exists: deleting }),
      create: (_ref: unknown, data: unknown) => operations.set('operation', data),
    }),
  }
  return { db, operation, operations }
}

describe('durable account operation lease', () => {
  it('keeps a lease until an outside-store operation actually completes', async () => {
    const f = fixture()
    let finish!: () => void
    const work = withAccountOperation(f.db, 'alice', 'rag_index', () => new Promise<void>(resolve => { finish = resolve }))
    await vi.waitFor(() => expect(f.operations.size).toBe(1))
    expect(f.operation.delete).not.toHaveBeenCalled()
    finish()
    await work
    expect(f.operations.size).toBe(0)
  })
  it('never starts a writer when the deletion marker exists', async () => {
    const f = fixture(true), work = vi.fn()
    await expect(withAccountOperation(f.db, 'alice', 'rag_index', work)).rejects.toThrow('deletion')
    expect(work).not.toHaveBeenCalled()
    expect(f.operations.size).toBe(0)
  })
  it('leaves the lease in place after an ambiguous remote failure', async () => {
    const f = fixture()
    await expect(withAccountOperation(f.db, 'alice', 'rag_index', async () => { throw new Error('timeout') })).rejects.toThrow('timeout')
    expect(f.operations.size).toBe(1)
    expect(f.operation.delete).not.toHaveBeenCalled()
  })
  it('leaves the lease in place when the release cannot be persisted', async () => {
    const f = fixture()
    f.operation.delete.mockRejectedValueOnce(new Error('unavailable'))
    await expect(withAccountOperation(f.db, 'alice', 'rag_index', async () => 1)).rejects.toThrow('unavailable')
    expect(f.operations.size).toBe(1)
  })
})
