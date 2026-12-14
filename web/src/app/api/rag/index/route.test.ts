import { afterEach, describe, expect, it, vi } from 'vitest'
import { NextRequest } from 'next/server'
import * as indexRoute from './route'
import { DELETE } from '../[entryId]/route'

const upstream = vi.fn()
afterEach(() => { upstream.mockReset(); vi.unstubAllGlobals() })

describe('rag index proxies', () => {
  it('exposes PUT only and forwards it as PUT /v1/rag/index with the token and body', async () => {
    expect(Object.keys(indexRoute)).toEqual(['PUT'])
    upstream.mockResolvedValue(new Response('{"ok":true,"chunks":1}', { status: 200, headers: { 'content-type': 'application/json' } }))
    vi.stubGlobal('fetch', upstream)
    const body = JSON.stringify({ entryId: 'e1', type: 'text', dayIndex: 1, wordCount: 1, chunks: ['x'] })

    const res = await indexRoute.PUT(new NextRequest('http://localhost/api/rag/index', {
      method: 'PUT', body, headers: { authorization: 'Bearer t', 'x-argo-ai-consent': 'granted' },
    }))

    expect(res.status).toBe(200)
    const [url, init] = upstream.mock.calls[0]
    expect(new URL(url).pathname).toBe('/v1/rag/index')
    expect(init.method).toBe('PUT')
    expect(init.body).toBe(body)
    // Only the token and content type travel upstream.
    expect(init.headers).toEqual({ authorization: 'Bearer t', 'content-type': 'application/json' })
  })

  it('passes a 403 consent refusal back unchanged, with one upstream call', async () => {
    upstream.mockResolvedValue(new Response('{"error":"AI data-sharing consent required"}', { status: 403 }))
    vi.stubGlobal('fetch', upstream)
    const res = await indexRoute.PUT(new NextRequest('http://localhost/api/rag/index', {
      method: 'PUT', body: '{}', headers: { authorization: 'Bearer t' },
    }))
    expect(res.status).toBe(403)
    expect(upstream).toHaveBeenCalledTimes(1)
  })

  it('rejects an unauthenticated call without going upstream', async () => {
    vi.stubGlobal('fetch', upstream)
    const res = await indexRoute.PUT(new NextRequest('http://localhost/api/rag/index', { method: 'PUT', body: '{}' }))
    expect(res.status).toBe(401)
    expect(upstream).not.toHaveBeenCalled()
  })

  it('forwards a delete as DELETE /v1/rag/{entryId}', async () => {
    upstream.mockResolvedValue(new Response('{"deleted":true}', { status: 200 }))
    vi.stubGlobal('fetch', upstream)
    const res = await DELETE(
      new NextRequest('http://localhost/api/rag/e%201', { method: 'DELETE', headers: { authorization: 'Bearer t' } }),
      { params: Promise.resolve({ entryId: 'e 1' }) },
    )
    expect(res.status).toBe(200)
    const [url, init] = upstream.mock.calls[0]
    expect(new URL(url).pathname).toBe('/v1/rag/e%201')
    expect(init.method).toBe('DELETE')
    expect(init.headers).toEqual({ authorization: 'Bearer t' })
  })
})
