import { describe, expect, it } from 'vitest'
import { cleanupExpiredReceipts } from './receiptCleanup'

function dbFixture(count: number) {
  let expired = count, deleted = 0
  return {
    collection(name: string) {
      if (name !== 'accountDeletionReceipts') throw new Error('unexpected collection')
      return { where(field: string, op: string, now: number) {
        expect([field, op, now]).toEqual(['expiresAtMs', '<=', 1000])
        return { limit(size: number) { return { async get() {
          const docs = Array.from({ length: Math.min(size, expired) }, (_, i) => ({ ref: { id: `fixture-${i}` } }))
          return { empty: docs.length === 0, size: docs.length, docs }
        } } } }
      } }
    },
    batch() { let count = 0; return { delete() { count++ }, async commit() { expired -= count; deleted += count } } },
    get deleted() { return deleted },
    get expired() { return expired },
  }
}
describe('expired deletion receipt cleanup', () => {
  it('removes at most 400 expired receipt documents per pass', async () => {
    const db = dbFixture(450)
    expect(await cleanupExpiredReceipts(db as any, 1000)).toBe(400)
    expect(db.expired).toBe(50)
    expect(await cleanupExpiredReceipts(db as any, 1000)).toBe(50)
    expect(db.deleted).toBe(450)
  })
  it('does nothing when no expired receipts exist', async () => {
    expect(await cleanupExpiredReceipts(dbFixture(0) as any, 1000)).toBe(0)
  })
})
