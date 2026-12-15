import { afterEach, expect, it, vi } from 'vitest'
vi.mock('next/server', () => ({
  NextResponse: class extends Response {
    static json(body: unknown, init?: ResponseInit) {
      return new Response(JSON.stringify(body), { ...init, headers: { 'content-type': 'application/json' } })
    }
  },
}))
import { POST } from './route'
afterEach(() => vi.unstubAllGlobals())

const URL_ = 'https://fixture/api/vault/object-urls'

it('rejects a request without an auth token', async () => {
  const upstream = vi.fn()
  vi.stubGlobal('fetch', upstream)
  const response = await POST(new Request(URL_, { method: 'POST', body: '{}' }) as any)
  expect(response.status).toBe(401)
  expect(upstream).not.toHaveBeenCalled()
})

it('forwards only the bearer token, the content type and the body', async () => {
  const answer = '{"objects":[]}'
  const upstream = vi.fn().mockResolvedValue(new Response(answer, { status: 200, headers: { 'content-type': 'application/json' } }))
  vi.stubGlobal('fetch', upstream)
  const body = JSON.stringify({ storageGeneration: 1, objects: [{ key: 'vault/current', op: 'get' }] })
  const response = await POST(
    new Request(URL_, {
      method: 'POST',
      headers: { authorization: 'Bearer t', cookie: 'session=1', 'x-ai-provider': 'x', 'content-type': 'text/plain' },
      body,
    }) as any,
  )
  expect(response.status).toBe(200)
  expect(await response.text()).toBe(answer)
  expect(response.headers.get('cache-control')).toBe('no-store')
  expect(upstream).toHaveBeenCalledTimes(1)
  const [url, init] = upstream.mock.calls[0]
  expect(url).toMatch(/\/v1\/vault\/object-urls$/)
  expect(init.method).toBe('POST')
  expect(init.body).toBe(body)
  expect(init.headers).toEqual({ authorization: 'Bearer t', 'content-type': 'application/json' })
})

it('passes the vault format version on, which the API needs before it signs a write', async () => {
  const upstream = vi.fn().mockResolvedValue(new Response('{"objects":[]}', { status: 200 }))
  vi.stubGlobal('fetch', upstream)
  await POST(
    new Request(URL_, {
      method: 'POST',
      headers: { authorization: 'Bearer t', 'x-argo-vault-format': '1', 'x-argo-device-id': 'd', cookie: 'session=1' },
      body: '{}',
    }) as any,
  )
  expect(upstream.mock.calls[0][1].headers).toEqual({
    authorization: 'Bearer t',
    'content-type': 'application/json',
    'x-argo-vault-format': '1',
  })
})

it('passes a refusal through with its status and body', async () => {
  const refusal = '{"error":"x","code":"condition_required","index":0}'
  vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response(refusal, { status: 400 })))
  const response = await POST(new Request(URL_, { method: 'POST', headers: { authorization: 'Bearer t' }, body: '{}' }) as any)
  expect(response.status).toBe(400)
  expect(await response.text()).toBe(refusal)
})

it('reports an unreachable API as 502', async () => {
  vi.stubGlobal('fetch', vi.fn().mockRejectedValue(new Error('down')))
  vi.spyOn(console, 'error').mockImplementation(() => {})
  const response = await POST(new Request(URL_, { method: 'POST', headers: { authorization: 'Bearer t' }, body: '{}' }) as any)
  expect(response.status).toBe(502)
})
