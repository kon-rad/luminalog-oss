import { describe, it, expect, vi, beforeEach } from 'vitest'

const apiPost = vi.fn()

vi.mock('@/lib/api/client', () => ({
  apiPost: (...args: unknown[]) => apiPost(...args),
}))

import { fetchSummary, fetchDailyPrompt, fetchRelated, searchChunks } from './ai'

describe('lib/api/ai', () => {
  beforeEach(() => {
    apiPost.mockReset()
  })

  it('fetchSummary posts to /api/ai/summary with the journalId and returns the payload', async () => {
    const payload = { text: 'a summary', model: 'gpt', generatedAt: '2026-07-04T00:00:00.000Z' }
    apiPost.mockResolvedValueOnce(payload)

    const result = await fetchSummary('journal-1')

    expect(apiPost).toHaveBeenCalledWith('/api/ai/summary', { journalId: 'journal-1' }, undefined, undefined)
    expect(result).toEqual(payload)
  })

  it('fetchDailyPrompt posts to /api/ai/daily-prompt with an empty body and returns the payload', async () => {
    const payload = {
      prompts: [{ area: 'gratitude', text: 'What are you grateful for?' }],
      text: 'What are you grateful for?',
      sourceEntryIds: ['e1'],
    }
    apiPost.mockResolvedValueOnce(payload)

    const result = await fetchDailyPrompt()

    expect(apiPost).toHaveBeenCalledWith('/api/ai/daily-prompt', {}, undefined, undefined)
    expect(result).toEqual(payload)
  })

  it('fetchRelated omits limit when undefined', async () => {
    const payload = { related: [] }
    apiPost.mockResolvedValueOnce(payload)

    const result = await fetchRelated('journal-1')

    expect(apiPost).toHaveBeenCalledWith('/api/rag/related', { journalId: 'journal-1' })
    expect(result).toEqual(payload)
  })

  it('fetchRelated includes limit when passed', async () => {
    const payload = { related: [] }
    apiPost.mockResolvedValueOnce(payload)

    await fetchRelated('journal-1', 10)

    expect(apiPost).toHaveBeenCalledWith('/api/rag/related', { journalId: 'journal-1', limit: 10 })
  })

  it('searchChunks posts the trimmed journal query to the chunk route only', async () => {
    apiPost.mockResolvedValueOnce({ hits: [{ entryId: 'e1', chunkIndex: 2, score: 0.8, revision: 4 }] })

    const result = await searchChunks({ queryText: '  hello  ', topK: 50, scope: 'journal' })

    expect(apiPost).toHaveBeenCalledTimes(1)
    expect(apiPost).toHaveBeenCalledWith('/api/rag/search', { queryText: 'hello', topK: 50, scope: 'journal' }, undefined)
    // Today's API sends neither flag: that reads as available and complete.
    expect(result).toEqual({ hits: [{ entryId: 'e1', chunkIndex: 2, score: 0.8, revision: 4 }], available: true, indexComplete: true })
  })

  it('searchChunks sends the conversation scope, excluded thread and abort signal', async () => {
    apiPost.mockResolvedValueOnce({ hits: [] })
    const signal = new AbortController().signal

    await searchChunks({ queryText: 'world', topK: 5, scope: 'conversation', excludeThreadId: 'thread-1' }, signal)

    expect(apiPost).toHaveBeenCalledWith(
      '/api/rag/search', { queryText: 'world', topK: 5, scope: 'conversation', excludeThreadId: 'thread-1' }, signal)
  })

  it('searchChunks reports the availability and index flags and drops malformed hits', async () => {
    apiPost.mockResolvedValueOnce({
      available: false, indexComplete: false,
      hits: [
        { entryId: 'ok', chunkIndex: 0, score: 0.5 },
        { entryId: 'a/b', chunkIndex: 0, score: 0.5 },
        { entryId: '', chunkIndex: 0, score: 0.5 },
        { entryId: 'neg', chunkIndex: -1, score: 0.5 },
        { entryId: 'frac', chunkIndex: 1.5, score: 0.5 },
        { entryId: 'noscore', chunkIndex: 0 },
        null, 'text',
      ],
    })

    const result = await searchChunks({ queryText: 'q', topK: 50 })

    expect(result).toEqual({ hits: [{ entryId: 'ok', chunkIndex: 0, score: 0.5 }], available: false, indexComplete: false })
  })

  it('searchChunks treats a reply without a hits array as unavailable, not as empty', async () => {
    apiPost.mockResolvedValueOnce({ error: 'something' })
    expect(await searchChunks({ queryText: 'q', topK: 50 })).toEqual({ hits: [], available: false, indexComplete: true })
  })

  it('searchChunks rejects on a transport failure instead of returning no hits', async () => {
    apiPost.mockRejectedValueOnce(new Error('offline'))
    await expect(searchChunks({ queryText: 'q', topK: 50 })).rejects.toThrow('offline')
  })

  it('searchChunks throws on an empty or whitespace-only query without calling apiPost', () => {
    expect(() => searchChunks({ queryText: '   ', topK: 50 })).toThrow('empty query')
    expect(apiPost).not.toHaveBeenCalled()
  })

  it('passes request tags through so automatic calls can be marked as background', async () => {
    apiPost.mockResolvedValue({ text: 's' })
    await fetchSummary('journal-1', { origin: 'background' })
    expect(apiPost).toHaveBeenLastCalledWith('/api/ai/summary', { journalId: 'journal-1' }, undefined, { origin: 'background' })

    apiPost.mockResolvedValue({ prompts: [], text: '', sourceEntryIds: [] })
    await fetchDailyPrompt({ origin: 'background' })
    expect(apiPost).toHaveBeenLastCalledWith('/api/ai/daily-prompt', {}, undefined, { origin: 'background' })
  })
})

it('forwards file filters and rejects an older server returning unfiltered hits', async () => {
  const request = { queryText: 'sun', topK: 5, fileFilter: { linksTo: 'photo' } }
  const hits = [{ entryId: 'a', chunkIndex: 1, score: 0.8 }]
  apiPost.mockResolvedValueOnce({ hits }).mockResolvedValueOnce({ hits, fileFiltered: true })
  expect(await searchChunks(request)).toMatchObject({ hits: [], available: false })
  expect(apiPost).toHaveBeenCalledWith('/api/rag/search', request, undefined)
  expect(await searchChunks(request)).toMatchObject({ hits, available: true })
})
