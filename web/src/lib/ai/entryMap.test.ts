import { describe, it, expect, vi, beforeEach } from 'vitest'
import type { JournalEntry } from '@/lib/firestore/models'

const apiPost = vi.fn()
const apiGet = vi.fn()
const updateCognitiveMap = vi.fn()

vi.mock('@/lib/api/client', () => ({
  apiPost: (...a: unknown[]) => apiPost(...a),
  apiGet: (...a: unknown[]) => apiGet(...a),
}))
vi.mock('@/lib/firestore/journals', () => ({
  updateCognitiveMap: (...a: unknown[]) => updateCognitiveMap(...a),
}))

const { ensureCognitiveMap } = await import('./entryMap')

/** What the POST answers now: a ticket, not a map. */
const ticket = { jobId: 'job-1', status: 'pending' }

const beats = [{
  id: 'b0', tier: 'map', kind: 'event', text: 'Signed up', quote: 'Signed up.',
  quoteStart: 0, domain: 'craft', isSpine: true, isKeeper: false,
  generality: 0.1, keepScore: 0.2, degree: 0, mentions: [],
}]

/** What a finished poll answers. */
const done = {
  status: 'done',
  v: 1,
  beats,
  edges: [],
  model: 'llama-3.3-70b',
  generatedAt: '2026-08-16T10:00:00.000Z',
}

const entry = (over: Partial<JournalEntry> = {}): JournalEntry =>
  ({ id: 'e1', type: 'text', content: 'Signed up.', ...over }) as JournalEntry

beforeEach(() => {
  // resetAllMocks, not clearAllMocks: clear wipes recorded calls but LEAVES the
  // implementation, so a mockRejectedValue set in one test leaks into the next.
  vi.resetAllMocks()
  apiPost.mockResolvedValue(ticket)
  apiGet.mockResolvedValue(done)
  updateCognitiveMap.mockResolvedValue(undefined)
})

describe('ensureCognitiveMap', () => {
  it('posts the plaintext content and persists the map', async () => {
    expect(await ensureCognitiveMap(entry())).toBe(true)
    expect(apiPost).toHaveBeenCalledWith('/v1/ai/entry-map', {
      content: 'Signed up.', type: 'text',
    }, undefined, { origin: undefined, operationId: expect.stringMatching(/^[0-9a-f-]{36}$/) })
    expect(updateCognitiveMap).toHaveBeenCalledWith('e1', expect.objectContaining({
      model: 'llama-3.3-70b',
      version: 1,
    }))
  })

  it('polls the job until the map lands, then persists it', async () => {
    apiGet
      .mockResolvedValueOnce({ status: 'pending' })
      .mockResolvedValueOnce(done)

    const result = await ensureCognitiveMap(entry(), { pollIntervalMs: 0 })

    expect(result).toBe(true)
    expect(apiGet).toHaveBeenCalledWith('/v1/ai/entry-map/job-1', expect.objectContaining({ operationId: expect.stringMatching(/^[0-9a-f-]{36}$/) }))
    expect(apiGet).toHaveBeenCalledTimes(2)
    // The POST and every poll for its result are one operation.
    const postTags = apiPost.mock.calls[0][3]
    expect(apiGet.mock.calls.every(call => call[1].operationId === postTags.operationId)).toBe(true)
    expect(updateCognitiveMap).toHaveBeenCalled()
  })

  it('persists nothing when the job fails', async () => {
    apiGet.mockResolvedValue({ status: 'failed', error: 'every model refused' })

    const result = await ensureCognitiveMap(entry(), { pollIntervalMs: 0 })

    expect(result).toBe(false)
    expect(updateCognitiveMap).not.toHaveBeenCalled()
  })

  it('persists nothing when the ceiling is reached', async () => {
    apiGet.mockResolvedValue({ status: 'pending' })

    const result = await ensureCognitiveMap(entry(), { pollIntervalMs: 0, pollCeilingMs: 5 })

    expect(result).toBe(false)
    expect(updateCognitiveMap).not.toHaveBeenCalled()
  })

  it('skips an entry that already has a fresh map', async () => {
    const fresh = entry({
      cognitiveMap: {
        map: { v: 1, beats: [], edges: [] }, generatedAt: new Date(), model: 'm', version: 1,
      },
    })
    expect(await ensureCognitiveMap(fresh)).toBe(false)
    expect(apiPost).not.toHaveBeenCalled()
  })

  it('skips an empty entry', async () => {
    expect(await ensureCognitiveMap(entry({ content: '   ' }))).toBe(false)
    expect(apiPost).not.toHaveBeenCalled()
  })

  it('de-dupes concurrent calls for the same entry', async () => {
    const [a, b] = await Promise.all([
      ensureCognitiveMap(entry()),
      ensureCognitiveMap(entry()),
    ])
    expect(apiPost).toHaveBeenCalledTimes(1)
    expect([a, b].filter(Boolean)).toHaveLength(1)
  })

  it('returns false and persists nothing when the endpoint fails', async () => {
    apiPost.mockRejectedValue(new Error('502'))
    expect(await ensureCognitiveMap(entry())).toBe(false)
    expect(updateCognitiveMap).not.toHaveBeenCalled()
  })

  it('returns false and persists nothing when a poll fails', async () => {
    apiGet.mockRejectedValue(new Error('502'))
    expect(await ensureCognitiveMap(entry())).toBe(false)
    expect(updateCognitiveMap).not.toHaveBeenCalled()
  })

  it('returns false when the response is not a structurally valid map', async () => {
    apiGet.mockResolvedValue({ status: 'done', v: 1, beats: 'nope', edges: [] })
    expect(await ensureCognitiveMap(entry())).toBe(false)
    expect(updateCognitiveMap).not.toHaveBeenCalled()
  })

  it('rejects a response whose edge points at a missing beat', async () => {
    apiGet.mockResolvedValue({
      ...done,
      edges: [{ from: 'b0', to: 'bZZ', type: 'caused', phrasing: 'x', polarity: 0 }],
    })
    expect(await ensureCognitiveMap(entry())).toBe(false)
    expect(updateCognitiveMap).not.toHaveBeenCalled()
  })

  it('returns false when the persist itself fails', async () => {
    updateCognitiveMap.mockRejectedValue(new Error('offline'))
    expect(await ensureCognitiveMap(entry())).toBe(false)
  })

  it('releases the in-flight claim after a failure so a retry can run', async () => {
    apiPost.mockRejectedValueOnce(new Error('502'))
    expect(await ensureCognitiveMap(entry())).toBe(false)
    apiPost.mockResolvedValue(ticket)
    expect(await ensureCognitiveMap(entry())).toBe(true)
  })

  it('tells the caller when the server declines a map the person asked for', async () => {
    const body = { error: 'allowance_exhausted', tier: 'pro', remainingCredits: 0, resetsAtMs: 1768435200000, upgradeTier: 'pro_plus' }
    apiPost.mockRejectedValueOnce(Object.assign(new Error('402'), { name: 'AllowanceError', origin: 'user', body }))
    const onRefused = vi.fn()

    expect(await ensureCognitiveMap(entry(), { onRefused })).toBe(false)
    expect(onRefused).toHaveBeenCalledWith({ kind: 'allowance_used', body })
    expect(updateCognitiveMap).not.toHaveBeenCalled()
  })

  it('stays silent when a background map request is declined', async () => {
    apiPost.mockRejectedValueOnce(Object.assign(new Error('402'), { name: 'ProRequiredError', origin: 'background' }))
    const onRefused = vi.fn()
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => {})

    expect(await ensureCognitiveMap(entry(), { origin: 'background', onRefused })).toBe(false)
    expect(apiPost.mock.calls.at(-1)?.[3]).toMatchObject({ origin: 'background' })
    expect(onRefused).not.toHaveBeenCalled()
    expect(warn).not.toHaveBeenCalled()
    warn.mockRestore()
  })
})
