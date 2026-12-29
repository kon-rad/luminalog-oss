import { afterEach, describe, expect, it, vi } from 'vitest'
import { NextRequest } from 'next/server'
import { GET as credits } from './route'
import { GET as usage } from './usage/route'
import { PUT as ragIndex } from '@/app/api/rag/index/route'
import { POST as ragSearch } from '@/app/api/rag/search/route'
import { POST as ragGraph } from '@/app/api/rag/graph/route'
import { POST as summary } from '@/app/api/ai/summary/route'
import { POST as chat } from '@/app/api/ai/chat/route'
import { POST as voiceTurn } from '@/app/api/ai/voice-turn/route'

const ID = '3f2b8c1e-5d4a-4b6f-9a7c-0e1d2c3b4a59'
const tags = { 'X-Argo-Capabilities': 'credits', 'X-Argo-AI-Origin': 'background', 'X-Argo-Operation-Id': ID }

afterEach(() => { vi.unstubAllGlobals(); vi.restoreAllMocks() })

describe('credits proxies', () => {
  it('forwards GET /api/credits to /v1/credits with auth and the capability header', async () => {
    const fetchMock = vi.fn().mockResolvedValue(new Response('{"tier":"pro"}', { headers: { 'content-type': 'application/json' } }))
    vi.stubGlobal('fetch', fetchMock)

    const res = await credits(new NextRequest('http://localhost/api/credits', {
      headers: { authorization: 'Bearer token', 'X-Argo-Capabilities': 'credits', 'x-unrelated-secret': 'do-not-forward' },
    }))

    expect(res.status).toBe(200)
    expect(await res.json()).toEqual({ tier: 'pro' })
    const [url, init] = fetchMock.mock.calls[0]
    expect(url).toMatch(/\/v1\/credits$/)
    expect(init.headers).toMatchObject({ authorization: 'Bearer token', 'X-Argo-Capabilities': 'credits' })
    expect(init.headers).not.toHaveProperty('x-unrelated-secret')
    expect(init.cache).toBe('no-store')
  })

  it('passes an upstream 404 through, so an older server reads as "no allowance to show"', async () => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response('{"error":"not_found"}', { status: 404 })))
    const res = await credits(new NextRequest('http://localhost/api/credits', { headers: { authorization: 'Bearer token' } }))
    expect(res.status).toBe(404)
  })

  it('forwards only limit and before to /v1/credits/usage, and only as integers', async () => {
    const fetchMock = vi.fn().mockImplementation(async () => new Response('{"items":[]}'))
    vi.stubGlobal('fetch', fetchMock)

    await usage(new NextRequest('http://localhost/api/credits/usage?limit=50&before=1765800000000&uid=someone-else', {
      headers: { authorization: 'Bearer token' },
    }))
    expect(fetchMock.mock.calls[0][0]).toMatch(/\/v1\/credits\/usage\?limit=50&before=1765800000000$/)

    await usage(new NextRequest('http://localhost/api/credits/usage?limit=abc&before=1%262', {
      headers: { authorization: 'Bearer token' },
    }))
    expect(fetchMock.mock.calls[1][0]).toMatch(/\/v1\/credits\/usage$/)
  })

  it.each([['credits', credits], ['usage', usage]] as const)('rejects an unauthenticated %s request without calling upstream', async (_name, handler) => {
    const fetchMock = vi.fn(); vi.stubGlobal('fetch', fetchMock)
    expect((await handler(new NextRequest('http://localhost/api/credits'))).status).toBe(401)
    expect(fetchMock).not.toHaveBeenCalled()
  })

  it.each([['credits', credits], ['usage', usage]] as const)('answers 502 when upstream is unreachable (%s)', async (_name, handler) => {
    vi.stubGlobal('fetch', vi.fn().mockRejectedValue(new Error('down')))
    const res = await handler(new NextRequest('http://localhost/api/credits', { headers: { authorization: 'Bearer token' } }))
    expect(res.status).toBe(502)
  })
})

describe('AI and RAG proxies carry the allowance headers', () => {
  it.each([
    ['rag/index', 'PUT', ragIndex],
    ['rag/search', 'POST', ragSearch],
    ['rag/graph', 'POST', ragGraph],
    ['ai/summary', 'POST', summary],
    ['ai/chat', 'POST', chat],
    ['ai/voice-turn', 'POST', voiceTurn],
  ] as const)('forwards capability, origin and operation id on %s', async (name, method, handler) => {
    const fetchMock = vi.fn().mockResolvedValue(new Response('{}')); vi.stubGlobal('fetch', fetchMock)
    await handler(new NextRequest(`http://localhost/api/${name}`, {
      method,
      headers: { ...tags, authorization: 'Bearer token', 'x-unrelated-secret': 'do-not-forward' },
      body: '{}',
    }))
    const init = fetchMock.mock.calls[0][1]
    expect(init.headers).toMatchObject({ ...tags, authorization: 'Bearer token' })
    expect(init.headers).not.toHaveProperty('x-unrelated-secret')
  })

  it('passes a 402 allowance body through unchanged', async () => {
    const body = JSON.stringify({ error: 'allowance_exhausted', tier: 'pro', remainingCredits: 0, resetsAtMs: 1768435200000, upgradeTier: 'pro_plus' })
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response(body, { status: 402, headers: { 'content-type': 'application/json' } })))
    const res = await summary(new NextRequest('http://localhost/api/ai/summary', {
      method: 'POST', headers: { authorization: 'Bearer token' }, body: '{}',
    }))
    expect(res.status).toBe(402)
    expect(await res.text()).toBe(body)
  })
})
