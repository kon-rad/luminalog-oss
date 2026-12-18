import { vi, describe, it, expect, beforeEach } from 'vitest'

const col = {
  get: vi.fn(async () => ({ ids: [] as string[], metadatas: [] as any[] })),
  add: vi.fn(async () => {}),
  delete: vi.fn(async () => {}),
  query: vi.fn(async () => ({
    metadatas: [[{ entryId: 'e1', chunkIndex: 0 }, { entryId: 'e2', chunkIndex: 3 }]],
    distances: [[0.1, 0.4]],
  })),
}
const resetJournalsCollection = vi.fn()
vi.mock('../db/chroma', () => ({
  getJournalsCollection: async () => col,
  resetJournalsCollection: () => resetJournalsCollection(),
}))
vi.mock('./aiClient', () => ({ embed: vi.fn(async (t: string[]) => t.map(() => [0.1, 0.2, 0.3])) }))

import {
  indexEntryChunks, deleteEntryChunks, searchChunks, searchWhere, getEntryDay, CHUNKER_VERSION,
} from './ragStore'
import { embed } from './aiClient'

beforeEach(() => { vi.clearAllMocks() })

describe('indexEntryChunks', () => {
  it('purges old chunks, embeds, and adds one row per chunk with no text', async () => {
    const n = await indexEntryChunks({
      userId: 'u1', entryId: 'e1', type: 'text', dayIndex: 5, wordCount: 12,
      chunks: ['alpha', 'beta'],
    })
    expect(n).toBe(2)
    // delete-before-add (clean re-index)
    expect(col.delete).toHaveBeenCalledWith({
      where: { $and: [{ userId: { $eq: 'u1' } }, { entryId: { $eq: 'e1' } }] },
    })
    expect(embed).toHaveBeenCalledWith(['alpha', 'beta'])
    const addArg = (col.add as any).mock.calls[0][0]
    expect(addArg.ids).toEqual(['u1__e1__0', 'u1__e1__1'])
    expect(addArg.embeddings.length).toBe(2)
    expect(addArg.metadatas[1]).toEqual({
      userId: 'u1', entryId: 'e1', chunkIndex: 1, chunkerVersion: CHUNKER_VERSION,
      kind: 'journal', type: 'text', dayIndex: 5, wordCount: 12,
    })
    // NO document/text field anywhere in the payload
    expect(JSON.stringify(addArg)).not.toContain('alpha')
    expect(JSON.stringify(addArg)).not.toContain('beta')
  })

  it('self-heals a stale collection: resets the cache and retries once on NotFound', async () => {
    // First delete throws a Chroma NotFound (collection was wiped/recreated);
    // after resetJournalsCollection the retry succeeds.
    col.delete
      .mockRejectedValueOnce(Object.assign(new Error('The requested resource could not be found'), { name: 'ChromaNotFoundError' }))
      .mockResolvedValueOnce(undefined)
    const n = await indexEntryChunks({
      userId: 'u1', entryId: 'e1', type: 'text', dayIndex: 0, wordCount: 1, chunks: ['a'],
    })
    expect(n).toBe(1)
    expect(resetJournalsCollection).toHaveBeenCalledTimes(1)
    expect(col.add).toHaveBeenCalledTimes(1) // add still ran after the retry
  })

  it('marks conversation transcripts (chat: ids) so journal search can exclude them', async () => {
    await indexEntryChunks({
      userId: 'u1', entryId: 'chat:t1', type: 'text', dayIndex: 5, wordCount: 3, chunks: ['a'],
    })
    const addArg = (col.add as any).mock.calls[0][0]
    expect(addArg.metadatas[0].kind).toBe('conversation')
    expect(addArg.metadatas[0]).not.toHaveProperty('revision')
  })

  it('deletes and adds nothing for an empty chunk list', async () => {
    const n = await indexEntryChunks({
      userId: 'u1', entryId: 'e1', type: 'text', dayIndex: 0, wordCount: 0, chunks: [],
    })
    expect(n).toBe(0)
    expect(col.delete).toHaveBeenCalledTimes(1)
    expect(col.add).not.toHaveBeenCalled()
    expect(embed).not.toHaveBeenCalled()
  })
})

describe('getEntryDay', () => {
  it('returns the stored day in one userId-scoped metadata read', async () => {
    ;(col.get as any).mockResolvedValueOnce({ ids: ['u1__e9__0'], metadatas: [{ dayIndex: 20356 }] })
    expect(await getEntryDay('u1', 'e9')).toBe(20356)
    expect(col.get).toHaveBeenCalledTimes(1)
    expect(col.get).toHaveBeenCalledWith({
      where: { $and: [{ userId: { $eq: 'u1' } }, { entryId: { $eq: 'e9' } }] },
      include: ['metadatas'],
      limit: 1,
    })
  })

  it('returns null when the entry has no chunks', async () => {
    ;(col.get as any).mockResolvedValueOnce({ ids: [], metadatas: [] })
    expect(await getEntryDay('u1', 'e9')).toBeNull()
  })
})

describe('deleteEntryChunks', () => {
  it('deletes only the entry’s chunks, userId-scoped', async () => {
    await deleteEntryChunks('u1', 'e9')
    expect(col.delete).toHaveBeenCalledWith({
      where: { $and: [{ userId: { $eq: 'u1' } }, { entryId: { $eq: 'e9' } }] },
    })
  })
})

describe('searchChunks', () => {
  it('embeds the query, filters by userId, maps distance→similarity', async () => {
    const hits = await searchChunks('u1', 'how am i', 8)
    expect(embed).toHaveBeenCalledWith(['how am i'])
    const queryArg = (col.query as any).mock.calls[0][0]
    expect(queryArg.nResults).toBe(8)
    expect(queryArg.where).toEqual({ $and: [{ userId: { $eq: 'u1' } }, { kind: { $ne: 'file' } }] })
    expect(hits).toEqual([
      { entryId: 'e1', chunkIndex: 0, score: 0.9 },
      { entryId: 'e2', chunkIndex: 3, score: 0.6 },
    ])
  })
})

// A stand-in for Chroma that applies the where clause BEFORE truncating to nResults,
// the way the real store does, so these tests fail if a filter moves out of the clause.
// Rows are listed best match first. `$ne` matches rows that lack the key, as Chroma does.
type Row = Record<string, string | number>
function matches(row: Row, where: any): boolean {
  if (where.$and) return where.$and.every((w: any) => matches(row, w))
  const [key, cond] = Object.entries(where)[0] as [string, any]
  if ('$in' in cond) return cond.$in.includes(row[key])
  if ('$eq' in cond) return row[key] === cond.$eq
  if ('$ne' in cond) return row[key] !== cond.$ne
  throw new Error('unsupported where clause in test store')
}
function storeWith(rows: Row[]) {
  ;(col.query as any).mockImplementation(async (arg: any) => {
    const kept = rows.filter(row => matches(row, arg.where)).slice(0, arg.nResults)
    return { metadatas: [kept], distances: [kept.map(row => rows.indexOf(row) / 100)] }
  })
}
const ids = (hits: { entryId: string }[]) => hits.map(h => h.entryId)

describe('searchChunks filters', () => {
  const rows: Row[] = [
    { userId: 'u2', entryId: 'other-user-entry', chunkIndex: 0, kind: 'journal' },
    { userId: 'u1', entryId: 'chat:t1', chunkIndex: 0, kind: 'conversation' },
    { userId: 'u1', entryId: 'chat:t1', chunkIndex: 1, kind: 'conversation' },
    { userId: 'u1', entryId: 'chat:t2', chunkIndex: 0, kind: 'conversation' },
    { userId: 'u1', entryId: 'j-new', chunkIndex: 0, kind: 'journal', revision: 'r7' },
    { userId: 'u1', entryId: 'j-legacy', chunkIndex: 2 },
    { userId: 'u1', entryId: 'chat:legacy', chunkIndex: 0 },
    { userId: 'u1', entryId: 'j-numbered', chunkIndex: 0, kind: 'journal', revision: 4 },
    { userId: 'u1', entryId: 'j-blank-revision', chunkIndex: 0, kind: 'journal', revision: '' },
  ]
  beforeEach(() => { storeWith(rows) })

  it('never returns another account’s chunks, in any scope', async () => {
    for (const options of [{}, { scope: 'journal' as const }, { scope: 'conversation' as const }]) {
      expect(ids(await searchChunks('u1', 'q', 50, options))).not.toContain('other-user-entry')
      expect(ids(await searchChunks('u2', 'q', 50, options))).toEqual(['other-user-entry'])
      expect(await searchChunks('u3', 'q', 50, options)).toEqual([])
    }
  })

  it('puts the owner and document exclusion in unfiltered requests', () => {
    const base = [{ userId: { $eq: 'u1' } }, { kind: { $ne: 'file' } }]
    expect(searchWhere('u1')).toEqual({ $and: base })
    expect(searchWhere('u1', { scope: 'conversation' })).toEqual({ $and: base })
    expect(searchWhere('u1', { scope: 'journal' })).toEqual({
      $and: [...base, { kind: { $ne: 'conversation' } }],
    })
    expect(searchWhere('u1', { scope: 'conversation', excludeThreadId: 't1' })).toEqual({
      $and: [...base, { entryId: { $ne: 'chat:t1' } }],
    })
    expect(searchWhere('u1', { excludeThreadId: 't1' })).toEqual({ $and: base })
  })

  it('no scope keeps the released behaviour: journal entries and conversations together', async () => {
    expect(ids(await searchChunks('u1', 'q', 4))).toEqual(['chat:t1', 'chat:t1', 'chat:t2', 'j-new'])
    expect((col.query as any).mock.calls[0][0].nResults).toBe(4)
  })

  it('journal scope filters conversations out before ranking, so they take no slots', async () => {
    // Three conversation chunks outrank every journal chunk. A post-filter on the
    // top 2 would return nothing.
    expect(ids(await searchChunks('u1', 'q', 2, { scope: 'journal' }))).toEqual(['j-new', 'j-legacy'])
  })

  it('journal scope keeps journal rows indexed before `kind` existed and drops old chat rows', async () => {
    expect(ids(await searchChunks('u1', 'q', 50, { scope: 'journal' })))
      .toEqual(['j-new', 'j-legacy', 'j-numbered', 'j-blank-revision'])
  })

  it('journal scope never returns more than topK', async () => {
    expect((await searchChunks('u1', 'q', 1, { scope: 'journal' })).length).toBe(1)
    expect((col.query as any).mock.calls[0][0].nResults).toBe(2)
  })

  it('conversation scope searches journal entries and prior conversations', async () => {
    expect(ids(await searchChunks('u1', 'q', 5, { scope: 'conversation' })))
      .toEqual(['chat:t1', 'chat:t1', 'chat:t2', 'j-new', 'j-legacy'])
  })

  it('excludeThreadId drops the current thread before ranking, including old rows', async () => {
    expect(ids(await searchChunks('u1', 'q', 3, { scope: 'conversation', excludeThreadId: 't1' })))
      .toEqual(['chat:t2', 'j-new', 'j-legacy'])
    expect(ids(await searchChunks('u1', 'q', 50, { scope: 'conversation', excludeThreadId: 'legacy' })))
      .not.toContain('chat:legacy')
  })

  it('returns a revision only where the stored metadata has one', async () => {
    const hits = await searchChunks('u1', 'q', 50, { scope: 'journal' })
    expect(hits.find(h => h.entryId === 'j-new')).toEqual({
      entryId: 'j-new', chunkIndex: 0, score: 1 - 0.04, revision: 'r7',
    })
    expect(hits.find(h => h.entryId === 'j-numbered')?.revision).toBe(4)
    expect(hits.find(h => h.entryId === 'j-legacy')).toEqual({ entryId: 'j-legacy', chunkIndex: 2, score: 1 - 0.05 })
    expect(hits.find(h => h.entryId === 'j-blank-revision')).not.toHaveProperty('revision')
  })

  it('rejects when the embedding provider or the store fails, instead of returning no hits', async () => {
    ;(embed as any).mockRejectedValueOnce(new Error('provider down'))
    await expect(searchChunks('u1', 'q', 5)).rejects.toThrow('provider down')
    ;(col.query as any).mockRejectedValueOnce(new Error('store down'))
    await expect(searchChunks('u1', 'q', 5, { scope: 'journal' })).rejects.toThrow('store down')
  })
})

it('binds embeddings to the current file revision and filters before ranking', async () => {
  await indexEntryChunks({ userId: 'u1', entryId: 'e1', type: 'text', dayIndex: 0,
    wordCount: 1, chunks: ['secret'], fileRevision: 7 })
  const row = (col.add as any).mock.calls[0][0].metadatas[0]
  expect(row).toMatchObject({ revision: 7, fileKey: 'e1:7' })
  const options = { fileKeys: ['e1:7'], scope: 'journal' as const }
  storeWith([{ ...row, fileKey: 'e1:6', revision: 6 }, { ...row, userId: 'u2' }, row])
  expect(await searchChunks('u1', 'q', 1, options)).toEqual([
    { entryId: 'e1', revision: 7, score: 0.98, chunkIndex: 0 },
  ])
  expect((col.query as any).mock.calls[0][0].where).toEqual({
    $and: [{ userId: { $eq: 'u1' } }, { kind: { $ne: 'file' } }, { kind: { $ne: 'conversation' } }, { fileKey: { $in: ['e1:7'] } }],
  })
  expect(await searchChunks('u1', 'q', 3, { fileKeys: [] })).toEqual([])
  expect(col.query).toHaveBeenCalledTimes(1)
})

it('keeps generic documents out of ordinary journal and chat retrieval', async () => {
  storeWith([{ userId: 'u1', entryId: 'pdf', kind: 'file', fileKey: 'pdf:1', chunkIndex: 0 }])
  expect(await searchChunks('u1', 'q', 1)).toEqual([])
  expect(await searchChunks('u1', 'q', 1, { scope: 'conversation' })).toEqual([])
  expect(ids(await searchChunks('u1', 'q', 1, { fileKeys: ['pdf:1'] }))).toEqual(['pdf'])
})
