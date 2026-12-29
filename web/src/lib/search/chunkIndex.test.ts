import { beforeEach, describe, expect, it, vi } from 'vitest'

const world = vi.hoisted(() => ({ uid: 'alice' as string | null }))

vi.mock('@/lib/firebase', () => ({
  auth: {
    get currentUser() {
      return world.uid ? { uid: world.uid, getIdToken: async () => 'token-' + world.uid } : null
    },
  },
  db: {},
}))

import { chunkIndexBody, dayIndexFor, indexEntryChunks, indexWordCount, removeEntryChunks } from './chunkIndex'
import { aiRequestHeaders } from '@/lib/ai/settings'

const fetchMock = vi.fn()

beforeEach(() => {
  world.uid = 'alice'
  fetchMock.mockReset().mockResolvedValue(new Response('{"ok":true}', { status: 200 }))
  vi.stubGlobal('fetch', fetchMock)
})

describe('index request body', () => {
  it('matches the iOS day index and word count rules', () => {
    expect(dayIndexFor(new Date('1970-01-02T00:00:00Z'))).toBe(1)
    expect(dayIndexFor(new Date('2026-07-10T23:59:59Z'))).toBe(20644)
    // Values from the Swift rule: split on space, tab, newline; CRLF does not split.
    expect(indexWordCount('a  b\n\nc\td\r\ne')).toBe(4)
    expect(indexWordCount('   ')).toBe(0)
  })

  it('has exactly entryId, type, dayIndex, wordCount and chunks', () => {
    expect(chunkIndexBody('e1', 'two words', new Date('2026-07-10T12:00:00Z'))).toEqual({
      entryId: 'e1', type: 'text', dayIndex: 20644, wordCount: 2, chunks: ['two words'],
    })
  })
})

describe('indexEntryChunks over the wire', () => {
  it('sends one PUT to /api/rag/index with the bearer token and no consent statement', async () => {
    expect(await indexEntryChunks('e1', 'two words', new Date('2026-07-10T12:00:00Z'))).toBe('indexed')

    expect(fetchMock).toHaveBeenCalledTimes(1)
    const [path, init] = fetchMock.mock.calls[0]
    expect(path).toBe('/api/rag/index')
    expect(init.method).toBe('PUT')
    expect(JSON.parse(init.body)).toEqual({ entryId: 'e1', type: 'text', dayIndex: 20644, wordCount: 2, chunks: ['two words'] })
    expect(init.headers).toMatchObject({
      authorization: 'Bearer token-alice',
      'content-type': 'application/json',
      'X-Argo-Capabilities': 'credits',
      'X-Argo-AI-Origin': 'background',
      'X-Argo-Operation-Id': expect.any(String),
    })
    expect(Object.keys(init.headers).join(' ').toLowerCase()).not.toContain('consent')
    expect(aiRequestHeaders('/api/rag/index', 'alice')).toEqual({})
  })

  it('a 403 consent refusal is final: one request, no retry, no opt-in', async () => {
    fetchMock.mockResolvedValue(new Response('{"error":"AI data-sharing consent required"}', { status: 403 }))
    expect(await indexEntryChunks('e1', 'two words', new Date())).toBe('refused')
    expect(fetchMock).toHaveBeenCalledTimes(1)
    expect(fetchMock.mock.calls[0][0]).toBe('/api/rag/index')
  })

  it('a 402 plan refusal is final and other failures resolve as failed', async () => {
    fetchMock.mockResolvedValueOnce(new Response('{}', { status: 402 }))
    expect(await indexEntryChunks('e1', 'x', new Date())).toBe('refused')
    fetchMock.mockResolvedValueOnce(new Response('{"error":"Index failed"}', { status: 500 }))
    expect(await indexEntryChunks('e1', 'x', new Date())).toBe('failed')
    fetchMock.mockRejectedValueOnce(new TypeError('Failed to fetch'))
    expect(await indexEntryChunks('e1', 'x', new Date())).toBe('failed')
    expect(fetchMock).toHaveBeenCalledTimes(3)
  })

  it('does not index when signed out, or when the account changes during the date lookup', async () => {
    world.uid = null
    expect(await indexEntryChunks('e1', 'x', new Date())).toBe('skipped')

    world.uid = 'alice'
    let release!: (date: Date) => void
    const lookup = new Promise<Date>((resolve) => { release = resolve })
    const pending = indexEntryChunks('e1', 'private words', lookup)
    world.uid = 'bob'
    release(new Date())
    expect(await pending).toBe('skipped')
    expect(fetchMock).not.toHaveBeenCalled()
  })

  it('a call bound to one account is skipped once another user is signed in', async () => {
    fetchMock.mockImplementation(async () => new Response('{"ok":true}', { status: 200 }))
    expect(await indexEntryChunks('e1', 'x', new Date(), 'alice')).toBe('indexed')
    expect(await removeEntryChunks('e1', 'alice')).toBe('removed')
    expect(fetchMock).toHaveBeenCalledTimes(2)
    world.uid = 'bob'
    expect(await indexEntryChunks('e1', 'private words', new Date(), 'alice')).toBe('skipped')
    expect(await removeEntryChunks('e1', 'alice')).toBe('skipped')
    expect(fetchMock).toHaveBeenCalledTimes(2)
  })

  it('does not index when the browser cannot count graphemes like iOS', async () => {
    const intl = Intl as { Segmenter?: unknown }
    const segmenter = intl.Segmenter
    intl.Segmenter = undefined // simulate an older browser
    try {
      expect(await indexEntryChunks('e1', 'x', new Date())).toBe('skipped')
    } finally {
      intl.Segmenter = segmenter
    }
    expect(fetchMock).not.toHaveBeenCalled()
  })
})

describe('removeEntryChunks over the wire', () => {
  it('sends one DELETE to /api/rag/{entryId}', async () => {
    expect(await removeEntryChunks('e 1')).toBe('removed')
    const [path, init] = fetchMock.mock.calls[0]
    expect(path).toBe('/api/rag/e%201')
    expect(init.method).toBe('DELETE')
    expect(init.body).toBeUndefined()
  })

  it('never throws on failure', async () => {
    fetchMock.mockRejectedValue(new TypeError('Failed to fetch'))
    expect(await removeEntryChunks('e1')).toBe('failed')
    expect(fetchMock).toHaveBeenCalledTimes(1)
  })
})

it('sends the committed file revision with the existing embedding request', async () => {
  await indexEntryChunks('e1', 'two words', new Date(), 'alice', 7)
  expect(JSON.parse(fetchMock.mock.calls[0][1].body)).toMatchObject({ entryId: 'e1', fileRevision: 7 })
})
