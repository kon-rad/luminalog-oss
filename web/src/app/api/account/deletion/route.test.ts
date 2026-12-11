import { afterEach, expect, it, vi } from 'vitest'
vi.mock('next/server', () => ({
  NextResponse: class extends Response {
    static json(body: unknown, init?: ResponseInit) { return new Response(JSON.stringify(body), { ...init, headers: { 'content-type': 'application/json' } }) }
  },
}))
import { POST } from './route'
afterEach(() => vi.unstubAllGlobals())

it('rejects a request without an auth token', async () => {
  const upstream = vi.fn()
  vi.stubGlobal('fetch', upstream)
  const response = await POST(new Request('https://fixture/api/account/deletion', { method: 'POST' }) as any)
  expect(response.status).toBe(401)
  expect(upstream).not.toHaveBeenCalled()
})

it('forwards the authenticated deletion request and proof to the API', async () => {
  const upstream = vi.fn().mockResolvedValue(new Response('{"status":"completed"}', { status: 200 }))
  vi.stubGlobal('fetch', upstream)
  const body = JSON.stringify({ deletionProof: 'p' })
  const response = await POST(new Request('https://fixture/api/account/deletion', { method: 'POST', headers: { authorization: 'Bearer t' }, body }) as any)
  expect(response.status).toBe(200)
  expect(upstream).toHaveBeenCalledWith(expect.stringContaining('/v1/account/deletion'), expect.objectContaining({ method: 'POST', body, headers: { authorization: 'Bearer t', 'content-type': 'application/json' } }))
})

it('reports an unreachable API as 502', async () => {
  vi.stubGlobal('fetch', vi.fn().mockRejectedValue(new Error('down')))
  const response = await POST(new Request('https://fixture/api/account/deletion', { method: 'POST', headers: { authorization: 'Bearer t' } }) as any)
  expect(response.status).toBe(502)
})
