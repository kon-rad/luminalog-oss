import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { NextRequest } from 'next/server'
import { POST } from './route'

describe('POST /api/ai/voice-speech', () => {
  const fetchMock = vi.fn()

  beforeEach(() => {
    fetchMock.mockReset()
    vi.stubGlobal('fetch', fetchMock)
  })

  afterEach(() => {
    vi.unstubAllGlobals()
  })

  it('returns 401 without an authorization header', async () => {
    const req = new NextRequest('http://localhost/api/ai/voice-speech', {
      method: 'POST',
      body: JSON.stringify({ text: 'Hello', voice: 'af_bella' }),
    })
    const res = await POST(req)
    expect(res.status).toBe(401)
    expect(fetchMock).not.toHaveBeenCalled()
  })

  it('forwards auth, credit headers, and returns PCM audio with sample rate', async () => {
    const pcm = new Uint8Array([1, 2, 3, 4])
    fetchMock.mockResolvedValue(
      new Response(pcm, {
        status: 200,
        headers: { 'content-type': 'audio/pcm', 'x-audio-sample-rate': '24000' },
      }),
    )
    const opId = '11111111-1111-4111-8111-111111111111'
    const req = new NextRequest('http://localhost/api/ai/voice-speech', {
      method: 'POST',
      headers: {
        authorization: 'Bearer tok-123',
        'x-argo-capabilities': 'credits',
        'x-argo-operation-id': opId,
      },
      body: JSON.stringify({ text: 'Hello there.', voice: 'bm_fable', personaId: 'aristotle' }),
    })

    const res = await POST(req)
    expect(res.status).toBe(200)
    expect(res.headers.get('content-type')).toBe('audio/pcm')
    expect(res.headers.get('x-audio-sample-rate')).toBe('24000')
    expect(new Uint8Array(await res.arrayBuffer())).toEqual(pcm)

    const [url, init] = fetchMock.mock.calls[0]
    expect(url).toMatch(/\/v1\/ai\/voice-speech$/)
    expect(init.headers.authorization).toBe('Bearer tok-123')
    expect(init.headers['X-Argo-Capabilities']).toBe('credits')
    expect(init.headers['X-Argo-Operation-Id']).toBe(opId)
  })

  it('passes through 402 credit refusals and maps network errors to 502', async () => {
    fetchMock.mockResolvedValue(
      new Response(JSON.stringify({ error: 'allowance_exhausted' }), {
        status: 402,
        headers: { 'content-type': 'application/json' },
      }),
    )
    const req = new NextRequest('http://localhost/api/ai/voice-speech', {
      method: 'POST',
      headers: { authorization: 'Bearer tok-123' },
      body: JSON.stringify({ text: 'Hello', voice: 'af_bella' }),
    })
    const res = await POST(req)
    expect(res.status).toBe(402)

    fetchMock.mockRejectedValue(new Error('ECONNREFUSED'))
    const req2 = new NextRequest('http://localhost/api/ai/voice-speech', {
      method: 'POST',
      headers: { authorization: 'Bearer tok-123' },
      body: JSON.stringify({ text: 'Hello', voice: 'af_bella' }),
    })
    const res2 = await POST(req2)
    expect(res2.status).toBe(502)
  })
})
