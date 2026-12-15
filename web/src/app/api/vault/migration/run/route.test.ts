import { afterEach, expect, it, vi } from 'vitest'
vi.mock('next/server', () => ({
  NextResponse: class extends Response {
    static json(body: unknown, init?: ResponseInit) {
      return new Response(JSON.stringify(body), { ...init, headers: { 'content-type': 'application/json' } })
    }
  },
}))
import { GET, POST } from './route'

afterEach(() => vi.unstubAllGlobals())

const URL_ = 'https://fixture/api/vault/migration/run'
const KEY = '//////////////////////////////////////////8='

it('rejects a request without a token, before calling the API', async () => {
  const upstream = vi.fn()
  vi.stubGlobal('fetch', upstream)
  expect((await GET(new Request(URL_) as any)).status).toBe(401)
  expect((await POST(new Request(URL_, { method: 'POST', body: '{}' }) as any)).status).toBe(401)
  expect(upstream).not.toHaveBeenCalled()
})

it('GET forwards only the token and never caches the answer', async () => {
  const answer = '{"runId":"r1","state":"running","stage":"copying_entries","done":5,"total":12,"error":null,"dryRun":false}'
  const upstream = vi.fn().mockResolvedValue(new Response(answer, { status: 200, headers: { 'content-type': 'application/json' } }))
  vi.stubGlobal('fetch', upstream)
  const response = await GET(new Request(`${URL_}?uid=someone-else`, { headers: { authorization: 'Bearer t', cookie: 'session=1' } }) as any)
  expect(await response.text()).toBe(answer)
  expect(response.headers.get('cache-control')).toBe('no-store')
  const [url, init] = upstream.mock.calls[0]!
  expect(url).toMatch(/\/v1\/vault\/migration\/run$/)
  expect(init.method).toBe('GET')
  expect(init.headers).toEqual({ authorization: 'Bearer t' })
  expect(init.body).toBeUndefined()
})

it('POST passes the body on unchanged, with the status the API gave, and logs nothing', async () => {
  const log = vi.spyOn(console, 'log').mockImplementation(() => {})
  const error = vi.spyOn(console, 'error').mockImplementation(() => {})
  const upstream = vi.fn().mockResolvedValue(new Response('{"runId":"r1","state":"running"}', { status: 202 }))
  vi.stubGlobal('fetch', upstream)
  const body = JSON.stringify({ dataKey: KEY, dryRun: true })
  const response = await POST(new Request(URL_, { method: 'POST', headers: { authorization: 'Bearer t', cookie: 'session=1' }, body }) as any)
  expect(response.status).toBe(202)
  expect(await response.json()).toEqual({ runId: 'r1', state: 'running' })
  expect(response.headers.get('cache-control')).toBe('no-store')
  const [url, init] = upstream.mock.calls[0]!
  expect(url).toMatch(/\/v1\/vault\/migration\/run$/)
  expect(init.body).toBe(body)
  expect(init.headers).toEqual({ authorization: 'Bearer t', 'content-type': 'application/json' })
  // The key is in the body only: not in the address, not in a header, not in a log.
  expect(JSON.stringify([url, init.headers]).includes(KEY)).toBe(false)
  expect(log).not.toHaveBeenCalled()
  expect(error).not.toHaveBeenCalled()
  vi.restoreAllMocks()
})

it('an unreachable API is a 502 and the log line does not hold the key', async () => {
  const error = vi.spyOn(console, 'error').mockImplementation(() => {})
  vi.stubGlobal('fetch', vi.fn().mockRejectedValue(new Error('down')))
  const response = await POST(new Request(URL_, { method: 'POST', headers: { authorization: 'Bearer t' }, body: JSON.stringify({ dataKey: KEY }) }) as any)
  expect(response.status).toBe(502)
  expect(JSON.stringify(error.mock.calls.map((call) => call.map(String))).includes(KEY)).toBe(false)
  vi.restoreAllMocks()
})

it('passes a refusal through', async () => {
  vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response('{"error":"already_on_vault"}', { status: 409 })))
  const response = await POST(new Request(URL_, { method: 'POST', headers: { authorization: 'Bearer t' }, body: '{}' }) as any)
  expect(response.status).toBe(409)
  expect(await response.json()).toEqual({ error: 'already_on_vault' })
})
