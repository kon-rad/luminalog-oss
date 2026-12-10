import { describe, expect, it } from 'vitest'
import { FirestoreDeletionJobStore } from './firestoreJobStore'

function fixture(expiresAtMs: number): any {
  return { collection: (collection: string) => ({ doc: (id: string) => ({
    get: async () => collection === 'accountDeletionReceipts'
      ? { data: () => id === 'a'.repeat(64) ? { uid: 'synthetic-owner', expiresAtMs } : undefined }
      : { exists: id === 'synthetic-owner', data: () => ({ uid: 'synthetic-owner', state: 'completed' }) },
  }) }) }
}
describe('durable deletion status receipt', () => {
  it('resolves a hashed receipt while valid and rejects unknown or expired receipts', async () => {
    const store = new FirestoreDeletionJobStore(fixture(2000))
    expect((await store.getByReceipt('a'.repeat(64), 1999))?.state).toBe('completed')
    expect(await store.getByReceipt('a'.repeat(64), 2000)).toBeNull()
    expect(await store.getByReceipt('b'.repeat(64), 1)).toBeNull()
    expect(await store.getByReceipt('../invalid', 1)).toBeNull()
  })
})
