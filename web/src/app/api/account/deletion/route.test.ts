import { afterEach, expect, it, vi } from 'vitest'
vi.mock('next/server', () => ({
  NextResponse: class extends Response {
    static json(body: unknown, init?: ResponseInit) { return new Response(JSON.stringify(body), { ...init, headers: { 'content-type': 'application/json' } }) }
  },
}))
import { GET, POST } from './route'
afterEach(() => vi.unstubAllGlobals())

it('forwards a valid status receipt without an auth token', async () => {
  const upstream = vi.fn().mockResolvedValue(new Response('{"status":"completed"}', { status: 200 }))
  vi.stubGlobal('fetch', upstream)
  const receipt = 'x'.repeat(43)
  const response = await GET(new Request('https://fixture/api/account/deletion', { headers: { 'X-Deletion-Receipt': receipt } }) as any)
  expect(response.status).toBe(200)
  expect(upstream).toHaveBeenCalledWith(expect.stringContaining('/v1/account/deletion'), expect.objectContaining({ headers: { 'X-Deletion-Receipt': receipt } }))
})
it('rejects malformed receipts without forwarding', async () => {
  const upstream = vi.fn()
  vi.stubGlobal('fetch', upstream)
  const response = await GET(new Request('https://fixture/api/account/deletion', { headers: { 'X-Deletion-Receipt': 'bad' } }) as any)
  expect(response.status).toBe(400)
  expect(upstream).not.toHaveBeenCalled()
})
it('forwards the authenticated deletion request to the API', async () => {
  const upstream = vi.fn().mockResolvedValue(new Response('{"status":"pending"}', { status: 202 }))
  vi.stubGlobal('fetch', upstream)
  const response = await POST(new Request('https://fixture/api/account/deletion', { method: 'POST', headers: { authorization: 'Bearer synthetic' } }) as any)
  expect(response.status).toBe(202)
  expect(upstream).toHaveBeenCalledWith(expect.stringContaining('/v1/account/deletion'), expect.objectContaining({ method: 'POST', headers: { authorization: 'Bearer synthetic' } }))
})
