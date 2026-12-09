import { describe, it } from 'node:test'
import assert from 'node:assert/strict'
import { backfillGraphSourceRegistry, parseBackfillArgs } from './backfill-graph-source-registry'

function makeInMemoryDb(initialDocs: Record<string, Record<string, any>>) {
  const store = new Map<string, Record<string, any>>(
    Object.entries(initialDocs).map(([k, v]) => [k, { ...v }]),
  )

  const makeDocRef = (path: string): any => ({
    id: path.split('/').pop()!,
    path,
    get: async () => {
      const data = store.get(path)
      return { id: path.split('/').pop()!, exists: data !== undefined, data: () => (data ? { ...data } : undefined) }
    },
    collection: (sub: string) => makeCollectionRef(`${path}/${sub}`),
  })

  const makeCollectionRef = (colPath: string, filter?: { field: string; value: any }): any => ({
    doc: (id: string) => makeDocRef(`${colPath}/${id}`),
    where: (field: string, op: string, value: any) => {
      if (op !== '==') throw new Error(`Unsupported op ${op}`)
      return makeCollectionRef(colPath, { field, value })
    },
    get: async () => {
      const prefix = `${colPath}/`
      const docs: any[] = []
      for (const [key, val] of store.entries()) {
        if (!key.startsWith(prefix)) continue
        const rest = key.slice(prefix.length)
        if (rest.includes('/')) continue
        if (filter && val[filter.field] !== filter.value) continue
        docs.push({
          id: rest,
          exists: true,
          data: () => ({ ...val }),
        })
      }
      return { size: docs.length, docs }
    },
  })

  const db: any = {
    collection: (name: string) => makeCollectionRef(name),
    runTransaction: async (fn: any) => {
      const writes: Array<() => void> = []
      const tx = {
        get: (ref: any) => ref.get(),
        update: (ref: any, fields: Record<string, any>) => {
          writes.push(() => {
            const cur = store.get(ref.path)
            if (!cur) throw new Error(`NOT_FOUND: ${ref.path}`)
            store.set(ref.path, { ...cur, ...fields })
          })
        },
        set: (ref: any, data: Record<string, any>) => {
          writes.push(() => {
            store.set(ref.path, { ...data })
          })
        },
      }
      const result = await fn(tx)
      for (const apply of writes) apply()
      return result
    },
  }

  return { db, store }
}

describe('parseBackfillArgs', () => {
  it('defaults to dry-run when --apply is omitted', () => {
    assert.deepEqual(parseBackfillArgs([]), { apply: false, uid: undefined })
    assert.deepEqual(parseBackfillArgs(['--dry-run']), { apply: false, uid: undefined })
  })

  it('parses --apply and --uid', () => {
    assert.deepEqual(parseBackfillArgs(['--apply', '--uid', 'u1']), { apply: true, uid: 'u1' })
    assert.deepEqual(parseBackfillArgs(['--apply', '--uid=u2']), { apply: true, uid: 'u2' })
  })
})

describe('backfillGraphSourceRegistry', () => {
  const uuid1 = '11111111-1111-4111-8111-111111111111'
  const uuid2 = '22222222-2222-4222-8222-222222222222'
  const uuid3 = '33333333-3333-4333-8333-333333333333'

  it('dry-run reports counts without mutating Firestore', async () => {
    const { db, store } = makeInMemoryDb({
      'journals/j1': { userId: 'u1', content: 'legacy' },
      'chats/c1': { userId: 'u1', graphSourceIncarnation: uuid1, graphSourceGeneration: 2 },
      'userFacts/u1/graphSourceRegistry/chat_c1': { incarnation: uuid1, generation: 2, deleted: false },
    })
    const summary = await backfillGraphSourceRegistry(db, { apply: false, uuidFactory: () => uuid2 })
    assert.deepEqual(summary, { scanned: 2, migrated: 1, alreadyValid: 1, errors: 0 })
    assert.equal(store.get('journals/j1')?.graphSourceIncarnation, undefined)
    assert.equal(store.has('userFacts/u1/graphSourceRegistry/journal_j1'), false)
  })

  it('applies migration transactionally, preserves valid generation >= 1, and is idempotent', async () => {
    let idx = 0
    const uuids = [uuid2, uuid3]
    const { db, store } = makeInMemoryDb({
      'journals/j-legacy': { userId: 'u1', content: 'old' },
      'journals/j-gen': { userId: 'u1', content: 'has-gen', graphSourceGeneration: 4 },
      'journals/j-valid': { userId: 'u1', graphSourceIncarnation: uuid1, graphSourceGeneration: 3 },
      'userFacts/u1/graphSourceRegistry/journal_j-valid': { incarnation: uuid1, generation: 3, deleted: false },
      'chats/c-missing-reg': { userId: 'u1', graphSourceIncarnation: uuid1, graphSourceGeneration: 5 },
    })

    const first = await backfillGraphSourceRegistry(db, {
      apply: true,
      uuidFactory: () => uuids[idx++],
    })
    assert.deepEqual(first, { scanned: 4, migrated: 3, alreadyValid: 1, errors: 0 })

    assert.deepEqual(store.get('journals/j-legacy'), {
      userId: 'u1',
      content: 'old',
      graphSourceIncarnation: uuid2,
      graphSourceGeneration: 1,
    })
    assert.deepEqual(store.get('userFacts/u1/graphSourceRegistry/journal_j-legacy'), {
      incarnation: uuid2,
      generation: 1,
      deleted: false,
    })

    assert.deepEqual(store.get('journals/j-gen'), {
      userId: 'u1',
      content: 'has-gen',
      graphSourceIncarnation: uuid3,
      graphSourceGeneration: 4,
    })
    assert.deepEqual(store.get('userFacts/u1/graphSourceRegistry/journal_j-gen'), {
      incarnation: uuid3,
      generation: 4,
      deleted: false,
    })

    assert.deepEqual(store.get('userFacts/u1/graphSourceRegistry/chat_c-missing-reg'), {
      incarnation: uuid1,
      generation: 5,
      deleted: false,
    })

    // Second run is a no-op
    const second = await backfillGraphSourceRegistry(db, { apply: true })
    assert.deepEqual(second, { scanned: 4, migrated: 0, alreadyValid: 4, errors: 0 })
  })

  it('filters by --uid and reports errors without overwriting tombstones', async () => {
    const errors: unknown[][] = []
    const logger = { error: (...args: unknown[]) => errors.push(args) }
    const { db, store } = makeInMemoryDb({
      'journals/j-u1': { userId: 'u1' },
      'journals/j-u2': { userId: 'u2' },
      'chats/c-tomb': { userId: 'u1', graphSourceIncarnation: uuid1, graphSourceGeneration: 1 },
      'userFacts/u1/graphSourceRegistry/chat_c-tomb': { incarnation: uuid1, generation: 2, deleted: true },
    })

    const summary = await backfillGraphSourceRegistry(db, {
      apply: true,
      uid: 'u1',
      uuidFactory: () => uuid2,
      logger,
    })
    assert.deepEqual(summary, { scanned: 2, migrated: 1, alreadyValid: 0, errors: 1 })
    assert.equal(store.get('journals/j-u2')?.graphSourceIncarnation, undefined)
    assert.equal(store.get('userFacts/u1/graphSourceRegistry/chat_c-tomb')?.deleted, true)
    assert.equal(errors.length, 1)
  })
})
