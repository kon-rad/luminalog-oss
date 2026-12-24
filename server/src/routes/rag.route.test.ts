import { SqlCatalogStore } from '../services/vault/catalogStore'
import { _setVaultCatalogForTests } from '../services/vault/accountBackend'
import { vi, describe, it, expect, beforeEach } from 'vitest'

vi.mock('../services/ragStore', () => ({
  indexEntryChunks: vi.fn(async () => 2),
  deleteEntryChunks: vi.fn(async () => {}),
  searchChunks: vi.fn(async () => [{ entryId: 'e1', chunkIndex: 0, score: 0.9 }]),
  getEntryDay: vi.fn(async () => 42),
  CHAT_ENTRY_PREFIX: 'chat:',
}))
vi.mock('../services/constellation/constellationService', () => ({
  updateConstellationForDay: vi.fn(async () => {}),
}))
vi.mock('../services/ragGraph', () => ({
  computeJournalGraph: vi.fn(async () => ({ nodes: ['e1', 'e2'], edges: [{ a: 'e1', b: 'e2', score: 0.8 }] })),
}))
// The route module imports auth/consent middleware at load time; stub them so the
// handlers can be exercised directly without Firebase.
vi.mock('../middleware/firebaseAuth', () => ({ firebaseAuth: vi.fn(), db: {} }))
vi.mock('../middleware/requireAiConsent', () => ({ requireAiConsent: vi.fn() }))
vi.mock('../middleware/requireCredits', () => ({ creditsGate: () => function requireCredits(_req: any, _res: any, next: any) { next() } }))

import { indexHandler, deleteHandler, searchHandler, graphHandler } from './rag'
import { indexEntryChunks, deleteEntryChunks, searchChunks, getEntryDay } from '../services/ragStore'
import { updateConstellationForDay } from '../services/constellation/constellationService'
import { computeJournalGraph } from '../services/ragGraph'

function mockRes() {
  const res: any = {}
  res.status = vi.fn(() => res)
  res.json = vi.fn(() => res)
  return res
}
beforeEach(() => { vi.clearAllMocks() })

describe('indexHandler', () => {
  it('400s when chunks is not a string array', async () => {
    const res = mockRes()
    await indexHandler({ uid: 'u1', body: { entryId: 'e1', chunks: 'nope' } } as any, res)
    expect(res.status).toHaveBeenCalledWith(400)
    expect(indexEntryChunks).not.toHaveBeenCalled()
  })

  it('indexes with uid from the token (not the body) and returns count', async () => {
    const res = mockRes()
    await indexHandler(
      { uid: 'u1', body: { entryId: 'e1', type: 'text', dayIndex: 5, wordCount: 12, userId: 'ATTACKER', chunks: ['a', 'b'] } } as any,
      res,
    )
    expect(indexEntryChunks).toHaveBeenCalledWith({
      userId: 'u1', entryId: 'e1', type: 'text', dayIndex: 5, wordCount: 12, chunks: ['a', 'b'],
    })
    expect(res.json).toHaveBeenCalledWith({ ok: true, entryId: 'e1', chunks: 2 })
  })

  it('refreshes the constellation for the indexed day', async () => {
    const res = mockRes()
    await indexHandler(
      { uid: 'u1', body: { entryId: 'e1', dayIndex: 5, chunks: ['a'] } } as any,
      res,
    )
    expect(updateConstellationForDay).toHaveBeenCalledWith('u1', 5)
  })

  it('still succeeds when the constellation refresh throws (non-fatal)', async () => {
    ;(updateConstellationForDay as any).mockRejectedValueOnce(new Error('boom'))
    const res = mockRes()
    await indexHandler(
      { uid: 'u1', body: { entryId: 'e1', dayIndex: 5, chunks: ['a'] } } as any,
      res,
    )
    expect(res.json).toHaveBeenCalledWith({ ok: true, entryId: 'e1', chunks: 2 })
  })
})

describe('deleteHandler', () => {
  it("reads the entry's day before purging and recomputes its constellation day", async () => {
    const res = mockRes()
    await deleteHandler({ uid: 'u1', params: { entryId: 'e9' } } as any, res)
    expect(getEntryDay).toHaveBeenCalledTimes(1)
    expect(getEntryDay).toHaveBeenCalledWith('u1', 'e9')
    expect((getEntryDay as any).mock.invocationCallOrder[0])
      .toBeLessThan((deleteEntryChunks as any).mock.invocationCallOrder[0])
    expect(deleteEntryChunks).toHaveBeenCalledWith('u1', 'e9')
    expect(updateConstellationForDay).toHaveBeenCalledWith('u1', 42)
    expect(res.json).toHaveBeenCalledWith({ deleted: true, entryId: 'e9' })
  })

  it('skips the constellation recompute when the entry had no indexed day', async () => {
    ;(getEntryDay as any).mockResolvedValueOnce(null)
    const res = mockRes()
    await deleteHandler({ uid: 'u1', params: { entryId: 'e9' } } as any, res)
    expect(deleteEntryChunks).toHaveBeenCalledWith('u1', 'e9')
    expect(updateConstellationForDay).not.toHaveBeenCalled()
    expect(res.json).toHaveBeenCalledWith({ deleted: true, entryId: 'e9' })
  })
})

describe('graphHandler', () => {
  it('returns the computed graph for the caller', async () => {
    const res = mockRes()
    await graphHandler({ uid: 'u1' } as any, res)
    expect(computeJournalGraph).toHaveBeenCalledWith('u1')
    expect(res.json).toHaveBeenCalledWith({ nodes: ['e1', 'e2'], edges: [{ a: 'e1', b: 'e2', score: 0.8 }] })
  })

  it('fails soft to an empty graph on error', async () => {
    ;(computeJournalGraph as any).mockRejectedValueOnce(new Error('boom'))
    const res = mockRes()
    await graphHandler({ uid: 'u1' } as any, res)
    expect(res.json).toHaveBeenCalledWith({ nodes: [], edges: [] })
  })
})

describe('searchHandler', () => {
  const search = (body: unknown, uid = 'u1') => {
    const res = mockRes()
    return searchHandler({ uid, body } as any, res).then(() => res)
  }

  it('400s on missing queryText', async () => {
    const res = await search({})
    expect(res.status).toHaveBeenCalledWith(400)
    expect(searchChunks).not.toHaveBeenCalled()
  })

  it('keeps the released request shape working: clamps topK to 50, no scope', async () => {
    const res = await search({ queryText: 'hi', topK: 999 })
    expect(searchChunks).toHaveBeenCalledWith('u1', 'hi', 50, {})
    expect(res.status).not.toHaveBeenCalled()
    const payload = res.json.mock.calls[0][0]
    // Old clients read only `hits`, with the same per-hit fields as before.
    expect(payload.hits).toEqual([{ entryId: 'e1', chunkIndex: 0, score: 0.9 }])
    expect(payload).toEqual({ hits: payload.hits, available: true })
    expect(payload).not.toHaveProperty('indexComplete')
  })

  it('defaults topK to 8', async () => {
    await search({ queryText: 'hi' })
    expect(searchChunks).toHaveBeenCalledWith('u1', 'hi', 8, {})
  })

  it('falls back to the default for a topK that is not a finite number', async () => {
    await search({ queryText: 'hi', topK: NaN })
    await search({ queryText: 'hi', topK: '50' })
    expect((searchChunks as any).mock.calls.map((c: any[]) => c[2])).toEqual([8, 8])
  })

  it('reports a completed search with no matches as available', async () => {
    ;(searchChunks as any).mockResolvedValueOnce([])
    const res = await search({ queryText: 'hi' })
    expect(res.status).not.toHaveBeenCalled()
    expect(res.json).toHaveBeenCalledWith({ hits: [], available: true })
  })

  it('reports a failed retrieval as unavailable, still 200 with an empty hits array', async () => {
    ;(searchChunks as any).mockRejectedValueOnce(new Error('embedding provider down'))
    const res = await search({ queryText: 'hi' })
    expect(res.status).not.toHaveBeenCalled()
    expect(res.json).toHaveBeenCalledWith({ hits: [], available: false })
  })

  it('never logs the query text or the provider message on failure', async () => {
    const logged: unknown[][] = []
    const spies = (['error', 'warn', 'log', 'info'] as const).map(level =>
      vi.spyOn(console, level).mockImplementation((...args: unknown[]) => { logged.push(args) }))
    ;(searchChunks as any).mockRejectedValueOnce(new Error('upstream rejected input: my secret diary line'))
    await search({ queryText: 'my secret diary line' })
    spies.forEach(spy => spy.mockRestore())
    expect(logged.length).toBe(1)
    expect(JSON.stringify(logged)).not.toContain('secret diary')
  })

  it('takes the owner from the token and ignores a userId in the body', async () => {
    await search({ queryText: 'hi', userId: 'u1', uid: 'u1' }, 'u2')
    expect(searchChunks).toHaveBeenCalledTimes(1)
    expect((searchChunks as any).mock.calls[0][0]).toBe('u2')
    expect(JSON.stringify((searchChunks as any).mock.calls[0])).not.toContain('u1')
  })

  it('journal scope allows up to 50 hits and defaults to 8', async () => {
    await search({ queryText: 'hi', scope: 'journal', topK: 50 })
    await search({ queryText: 'hi', scope: 'journal', topK: 51 })
    await search({ queryText: 'hi', scope: 'journal' })
    expect((searchChunks as any).mock.calls.map((c: any[]) => c.slice(2))).toEqual([
      [50, { scope: 'journal' }], [50, { scope: 'journal' }], [8, { scope: 'journal' }],
    ])
  })

  it('conversation scope caps topK at 5 and defaults to 5', async () => {
    await search({ queryText: 'hi', scope: 'conversation', topK: 50 })
    await search({ queryText: 'hi', scope: 'conversation' })
    await search({ queryText: 'hi', scope: 'conversation', topK: 2 })
    await search({ queryText: 'hi', scope: 'conversation', topK: 0 })
    expect((searchChunks as any).mock.calls.map((c: any[]) => c[2])).toEqual([5, 5, 2, 1])
  })

  it('conversation scope passes excludeThreadId, with or without the chat: prefix', async () => {
    await search({ queryText: 'hi', scope: 'conversation', excludeThreadId: 't1' })
    await search({ queryText: 'hi', scope: 'conversation', excludeThreadId: 'chat:t1' })
    const expected = ['u1', 'hi', 5, { scope: 'conversation', excludeThreadId: 't1' }]
    expect((searchChunks as any).mock.calls).toEqual([expected, expected])
  })

  it('ignores excludeThreadId outside conversation scope', async () => {
    await search({ queryText: 'hi', excludeThreadId: 't1' })
    await search({ queryText: 'hi', scope: 'journal', excludeThreadId: 't1' })
    expect((searchChunks as any).mock.calls.map((c: any[]) => c[3])).toEqual([{}, { scope: 'journal' }])
  })

  it('400s on an unknown scope or a malformed excludeThreadId', async () => {
    for (const body of [
      { queryText: 'hi', scope: 'everything' },
      { queryText: 'hi', scope: 7 },
      { queryText: 'hi', scope: 'conversation', excludeThreadId: '' },
      { queryText: 'hi', scope: 'conversation', excludeThreadId: 'chat:' },
      { queryText: 'hi', scope: 'conversation', excludeThreadId: 12 },
      { queryText: 'hi', scope: 'conversation', excludeThreadId: 'a/b' },
      { queryText: 'hi', scope: 'conversation', excludeThreadId: 'x'.repeat(201) },
    ]) {
      const res = await search(body)
      expect(res.status).toHaveBeenCalledWith(400)
    }
    expect(searchChunks).not.toHaveBeenCalled()
  })
})

it('resolves links as the logged-in owner and never broadens an empty or invalid selection', async () => {
  const store = new SqlCatalogStore({} as any)
  const find = vi.spyOn(store, 'findFiles')
  const entry = { itemId: 'e1', itemType: 'entry', revision: 7, entryType: 'text',
    links: ['a'], localModel: false, updatedAtMs: 42 }
  find.mockResolvedValue([entry, { ...entry, itemId: 't', itemType: 'conversation' },
    { ...entry, itemId: 'local', itemType: 'conversation', localModel: true }])
  _setVaultCatalogForTests(() => store)
  try {
    const request = (fileFilter: unknown) => ({ uid: 'u1', body: { queryText: 'q', fileFilter } } as any)
    const res = mockRes()
    await searchHandler(request({ linksTo: 'a' }), res)
    expect(find).toHaveBeenCalledWith('u1', { linksTo: 'a' }, 1001)
    expect(searchChunks).toHaveBeenCalledWith('u1', 'q', 8, { fileKeys: ['e1:7', 'chat:t:7'] })
    await searchHandler(request({ uid: 'u2' }), res)
    expect(res.status).toHaveBeenCalledWith(400)
    find.mockResolvedValueOnce([])
    await searchHandler(request({ linkedFrom: 'missing' }), res)
    expect(res.json).toHaveBeenCalledWith({ hits: [], available: true, fileFiltered: true })
    expect(searchChunks).toHaveBeenCalledTimes(1)

    find.mockResolvedValue([entry])
    const index = (fileRevision: number) => indexHandler({ uid: 'u1',
      body: { entryId: 'e1', chunks: ['a'], fileRevision } } as any, res)
    await index(6)
    expect(res.status).toHaveBeenCalledWith(409)
    expect(indexEntryChunks).not.toHaveBeenCalled()
    await index(7)
    expect(indexEntryChunks).toHaveBeenCalledWith(expect.objectContaining({ userId: 'u1', fileRevision: 7 }))
  } finally {
    _setVaultCatalogForTests()
  }
})
