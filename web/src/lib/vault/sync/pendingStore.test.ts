import 'fake-indexeddb/auto'
import { describe, expect, it } from 'vitest'
import type { Mutation } from './mutations'
import { PendingOperationStore, UncommittedOperationError, closeSyncConnections } from './pendingStore'

let serial = 0
const freshDb = () => `pending-test-${++serial}`

const mutation = (id: string): Mutation => ({ kind: 'delete', id, itemType: 'entry', deletedAtMs: 1 })
const staged = (id: string) => ({ createdAtMs: 1, vaultId: 'v', storageGeneration: 1, mutations: [mutation(id)] })

describe('pending operation store', () => {
  it('gives every operation a stable ID and keeps staging order', async () => {
    const store = new PendingOperationStore('alice', freshDb())
    const first = await store.add(staged('a'))
    const second = await store.add(staged('b'))
    const third = await store.add({ ...staged('c'), operationId: '7b1d6c1e-0000-4000-8000-000000000001' })
    expect(first.operationId).toMatch(/^[0-9a-f-]{36}$/)
    expect(second.operationId).not.toBe(first.operationId)
    expect(third.operationId).toBe('7b1d6c1e-0000-4000-8000-000000000001')
    const listed = await store.list()
    expect(listed.map((o) => o.seq)).toEqual([1, 2, 3])
    expect(listed.map((o) => o.operationId)).toEqual([first.operationId, second.operationId, third.operationId])
    expect(listed.every((o) => o.state === 'staged')).toBe(true)
  })

  it('survives a reload: a new connection finds the same operations, IDs and progress', async () => {
    const db = freshDb()
    const before = new PendingOperationStore('alice', db)
    const op = await before.add({ ...staged('a'), objects: [{ key: 'vault/objects/ab/x', bytes: new Uint8Array([1, 2, 3]) }] })
    await before.update(op.operationId, {
      state: 'objectsUploaded',
      attempt: { baseRevision: 4, revision: 5, manifestKey: 'm', segmentKeys: ['s'], records: [], notes: [] },
    })
    await closeSyncConnections()

    const after = new PendingOperationStore('alice', db)
    const [found] = await after.list()
    expect(found!.operationId).toBe(op.operationId)
    expect(found!.state).toBe('objectsUploaded')
    expect(found!.attempt?.revision).toBe(5)
    expect(found!.mutations).toEqual([mutation('a')])
    expect(Array.from(found!.objects![0]!.bytes)).toEqual([1, 2, 3])
    expect(await after.count()).toBe(1)
  })

  it('never removes an uncommitted change on its own', async () => {
    const store = new PendingOperationStore('alice', freshDb())
    const op = await store.add(staged('a'))
    for (const state of ['staged', 'objectsUploaded', 'pointerCommitted'] as const) {
      await store.update(op.operationId, { state })
      await expect(store.complete(op.operationId)).rejects.toBeInstanceOf(UncommittedOperationError)
      expect(await store.count()).toBe(1)
    }
    // Discarding needs the user's explicit choice.
    await expect(store.discard(op.operationId, {} as never)).rejects.toBeInstanceOf(UncommittedOperationError)
    expect(await store.count()).toBe(1)
    await store.update(op.operationId, { state: 'catalogCommitted' })
    await store.complete(op.operationId)
    expect(await store.count()).toBe(0)
  })

  it('keeps many operations: there is no cap and no age limit', async () => {
    const store = new PendingOperationStore('alice', freshDb())
    for (let i = 0; i < 300; i++) await store.add({ ...staged(`e-${i}`), createdAtMs: 1 })
    expect(await store.count()).toBe(300)
    expect((await store.list())[299]!.seq).toBe(300)
  })

  it('an explicit discard by the user removes exactly that operation', async () => {
    const store = new PendingOperationStore('alice', freshDb())
    const keep = await store.add(staged('a'))
    const drop = await store.add(staged('b'))
    await store.discard(drop.operationId, { confirmedByUser: true })
    expect((await store.list()).map((o) => o.operationId)).toEqual([keep.operationId])
  })

  it('is bound to its account: another account sees, changes and removes nothing', async () => {
    const db = freshDb()
    const alice = new PendingOperationStore('alice', db)
    const bob = new PendingOperationStore('bob', db)
    const a1 = await alice.add(staged('a'))
    await alice.setMeta('lastSeen', { revision: 9 })
    await bob.add(staged('b'))

    expect((await bob.list()).map((o) => o.uid)).toEqual(['bob'])
    expect(await bob.count()).toBe(1)
    expect(await bob.get(a1.operationId)).toBeUndefined()
    expect(await bob.getMeta('lastSeen')).toBeUndefined()
    await expect(bob.update(a1.operationId, { state: 'catalogCommitted' })).rejects.toThrow()
    await bob.complete(a1.operationId)
    await bob.discard(a1.operationId, { confirmedByUser: true })

    // Alice's row is untouched by everything bob did.
    const [mine] = await alice.list()
    expect(mine!.operationId).toBe(a1.operationId)
    expect(mine!.state).toBe('staged')
    expect(await alice.count()).toBe(1)
    // Sequence numbers are per account.
    expect((await bob.list())[0]!.seq).toBe(1)
  })

  it('gives each account its own stable device ID', async () => {
    const db = freshDb()
    const alice = await new PendingOperationStore('alice', db).deviceId()
    const bob = await new PendingOperationStore('bob', db).deviceId()
    expect(alice).toMatch(/^web-[0-9a-f-]{36}$/)
    expect(alice).not.toBe(bob)
    await closeSyncConnections()
    expect(await new PendingOperationStore('alice', db).deviceId()).toBe(alice)
  })
})
