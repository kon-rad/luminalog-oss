import { afterEach, describe, expect, it, vi } from 'vitest'
import { NextRequest } from 'next/server'
import { POST as chat } from '../ai/chat/route'
import { POST as voice } from '../ai/voice-turn/route'
import { POST as summary } from '../ai/summary/route'
import { POST as prompt } from '../ai/daily-prompt/route'
import { POST as search } from '../rag/search/route'
import { PUT as index } from '../rag/index/route'
import { apiPost, apiPut } from '@/lib/api/client'
import { streamChat } from '@/lib/api/chat'
import { aiRefusal, isAIRefused } from '@/lib/credits/refusal'

vi.mock('@/lib/firebase', () => ({
  auth: { currentUser: { uid: 'synthetic', getIdToken: async () => 'test' } },
}))

afterEach(() => vi.unstubAllGlobals())

// Route the real browser client through the Next handlers. Only the final
// upstream connection uses a synthetic response.
const routes = new Map([
  ['/api/ai/chat', chat], ['/api/ai/voice-turn', voice],
  ['/api/ai/summary', summary], ['/api/ai/daily-prompt', prompt],
  ['/api/rag/search', search], ['/api/rag/index', index],
])
function proxy(...responses: Response[]) {
  const upstream = vi.fn((_url: string, _init: RequestInit) => {
    const response = responses.shift()
    if (!response) throw new Error('Unexpected upstream retry')
    return response
  })
  vi.stubGlobal('fetch', async (url: string, init: RequestInit) => {
    const handler = routes.get(url)
    if (!handler) return upstream(url, init)
    return handler(new NextRequest(new Request('http://localhost' + url, init)))
  })
  return upstream
}

const exhausted = { error: 'allowance_exhausted', remainingCredits: 0, resetsAtMs: 1900000000000 }
const operationId = 'a94b60ef-3609-4534-b6c2-e2408275d364'
for (const tier of ['free', 'pro', 'pro_plus']) {
  const body = { ...exhausted, tier, upgradeTier: tier === 'pro' ? 'pro_plus' : null }
  describe(tier + ' exhaustion', () => {
    it.each(['journal', 'persona', 'voice', 'voice opening'])('%s waits for manual retry before streaming', async feature => {
      const upstream = proxy(Response.json(body, { status: 402 }),
        new Response('data: {"delta":"ok"}\n\ndata: [DONE]\n\n'))
      const onDelta = vi.fn()
      const spoken = feature.startsWith('voice')
      const send = () => streamChat('chat', feature === 'voice opening' ? undefined : 'test', undefined, {
        onDelta, operationId, companion: feature === 'journal' ? undefined : { id: 'sample', voice: spoken },
      })
      const error = await send().catch(e => e)
      expect(aiRefusal(error)).toEqual({ kind: 'allowance_used', body })
      expect(onDelta).not.toHaveBeenCalled()
      expect(upstream).toHaveBeenCalledTimes(1)
      await send()
      expect(onDelta).toHaveBeenCalledExactlyOnceWith('ok')
      expect(upstream).toHaveBeenCalledTimes(2)
      for (const [url, init] of upstream.mock.calls) {
        expect(new URL(url).pathname).toBe(spoken ? '/v1/ai/voice-turn/full' : '/v1/ai/chat')
        expect(new Headers(init.headers).get('x-argo-operation-id')).toBe(operationId)
      }
    })

    it.each(['ai/summary', 'ai/daily-prompt', 'rag/search'])('%s stops on 402 after a token refresh', async path => {
      const upstream = proxy(new Response(null, { status: 401 }), Response.json(body, { status: 402 }))
      const error = await apiPost('/api/' + path, {}).catch(e => e)
      expect(aiRefusal(error)).toEqual({ kind: 'allowance_used', body })
      expect(upstream).toHaveBeenCalledTimes(2)
      const ids = upstream.mock.calls.map(([, init]) => new Headers(init.headers).get('x-argo-operation-id'))
      expect(ids[0]).toBeTruthy()
      expect(ids[1]).toBe(ids[0])
    })
  })
}

it.each(['allowance_exhausted', 'allowance_reserved', 'pro_required'])('keeps %s quiet for background work', async error => {
  const reply = () => Response.json({ error }, { status: 402 })
  const upstream = proxy(reply(), reply())
  const tags = { origin: 'background' } as const
  for (const call of [
    () => apiPut('/api/rag/index', {}, tags),
    () => apiPost('/api/ai/summary', {}, undefined, tags),
  ]) {
    const failure = await call().catch(e => e)
    expect(isAIRefused(failure)).toBe(true)
    expect(aiRefusal(failure)).toBeNull()
  }
  expect(upstream).toHaveBeenCalledTimes(2)
  for (const [, init] of upstream.mock.calls) {
    expect(new Headers(init.headers).get('x-argo-ai-origin')).toBe('background')
  }
})

it.each([403, 409, 429, 503])('does not turn HTTP %i into a purchase prompt', async status => {
  const upstream = proxy(Response.json({ error: 'unavailable' }, { status }))
  const failure = await apiPost('/api/ai/summary', {}).catch(e => e)
  expect(failure).toBeInstanceOf(Error)
  expect(isAIRefused(failure)).toBe(false)
  expect(upstream).toHaveBeenCalledTimes(1)
})
