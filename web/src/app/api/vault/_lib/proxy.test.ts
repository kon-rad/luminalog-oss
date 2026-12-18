import { POST as index } from '../index/route'
import { afterEach, expect, it, vi } from 'vitest'
vi.mock('next/server', () => ({
  NextResponse: class extends Response {
    static json(body: unknown, init?: ResponseInit) {
      return new Response(JSON.stringify(body), { ...init, headers: { 'content-type': 'application/json' } })
    }
  },
}))
import { GET as account } from '../account/route'
import { GET as changes } from '../changes/route'
import { GET as items } from '../items/route'
import { POST as files } from '../files/route'
import { POST as revisions } from '../revisions/route'
import { GET as timeline } from '../timeline/route'

afterEach(() => vi.unstubAllGlobals())

const ORIGIN = 'https://fixture/api/vault'
const ok = (body = '{}') => vi.fn().mockResolvedValue(new Response(body, { status: 200, headers: { 'content-type': 'application/json' } }))

it('rejects every route without an auth token, before calling the API', async () => {
  const upstream = vi.fn()
  vi.stubGlobal('fetch', upstream)
  for (const [handler, path, method] of [
    [account, 'account', 'GET'],
    [changes, 'changes', 'GET'],
    [timeline, 'timeline', 'GET'],
    [items, 'items', 'GET'],
    [files, 'files', 'POST'], [index, 'index', 'POST'],
    [revisions, 'revisions', 'POST'],
  ] as const) {
    const response = await handler(new Request(`${ORIGIN}/${path}`, { method }) as any)
    expect(response.status).toBe(401)
  }
  expect(upstream).not.toHaveBeenCalled()
})

it('account: forwards only the bearer token and never caches the answer', async () => {
  const upstream = ok('{"backend":"firestore","migrationState":"none"}')
  vi.stubGlobal('fetch', upstream)
  const response = await account(
    new Request(`${ORIGIN}/account?uid=someone-else`, {
      headers: { authorization: 'Bearer t', cookie: 'session=1', 'x-argo-device-id': 'd' },
    }) as any,
  )
  expect(response.status).toBe(200)
  expect(response.headers.get('cache-control')).toBe('no-store')
  const [url, init] = upstream.mock.calls[0]
  expect(url).toMatch(/\/v1\/vault\/account$/)
  expect(init.method).toBe('GET')
  expect(init.headers).toEqual({ authorization: 'Bearer t' })
  expect(init.body).toBeUndefined()
})

it('timeline, changes and items pass their own query parameters and drop the rest', async () => {
  const upstream = ok()
  vi.stubGlobal('fetch', upstream)
  const headers = { authorization: 'Bearer t' }
  await timeline(new Request(`${ORIGIN}/timeline?type=entry&limit=20&before=1765.a%2Fb&uid=x`, { headers }) as any)
  await changes(new Request(`${ORIGIN}/changes?after=41&limit=200&uid=x`, { headers }) as any)
  await items(new Request(`${ORIGIN}/items?ids=a,b%23000001&uid=x`, { headers }) as any)
  const urls = upstream.mock.calls.map((call) => new URL(call[0]))
  expect(urls[0]!.pathname).toBe('/v1/vault/timeline')
  expect(Object.fromEntries(urls[0]!.searchParams)).toEqual({ type: 'entry', limit: '20', before: '1765.a/b' })
  expect(urls[1]!.pathname).toBe('/v1/vault/changes')
  expect(Object.fromEntries(urls[1]!.searchParams)).toEqual({ after: '41', limit: '200' })
  expect(urls[2]!.pathname).toBe('/v1/vault/items')
  expect(Object.fromEntries(urls[2]!.searchParams)).toEqual({ ids: 'a,b#000001' })
})

it('revisions: forwards the body, the format version and the device ID, nothing else', async () => {
  const upstream = ok('{"committed":true,"revision":2,"cursor":2,"replayed":false}')
  vi.stubGlobal('fetch', upstream)
  const body = JSON.stringify({ operationId: 'x', revision: 2 })
  const response = await revisions(
    new Request(`${ORIGIN}/revisions`, {
      method: 'POST',
      headers: {
        authorization: 'Bearer t',
        'x-argo-vault-format': '1',
        'x-argo-device-id': 'web-1',
        cookie: 'session=1',
        'x-ai-provider': 'x',
      },
      body,
    }) as any,
  )
  expect(await response.json()).toEqual({ committed: true, revision: 2, cursor: 2, replayed: false })
  const [url, init] = upstream.mock.calls[0]
  expect(url).toMatch(/\/v1\/vault\/revisions$/)
  expect(init.body).toBe(body)
  expect(init.headers).toEqual({
    authorization: 'Bearer t',
    'content-type': 'application/json',
    'x-argo-vault-format': '1',
    'x-argo-device-id': 'web-1',
  })
})

it('passes a refusal through with its status and body, and reports an unreachable API as 502', async () => {
  const refusal = '{"error":"predecessor_mismatch","headRevision":44}'
  vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response(refusal, { status: 409 })))
  const refused = await revisions(
    new Request(`${ORIGIN}/revisions`, { method: 'POST', headers: { authorization: 'Bearer t' }, body: '{}' }) as any,
  )
  expect(refused.status).toBe(409)
  expect(await refused.text()).toBe(refusal)

  vi.stubGlobal('fetch', vi.fn().mockRejectedValue(new Error('down')))
  vi.spyOn(console, 'error').mockImplementation(() => {})
  const down = await account(new Request(`${ORIGIN}/account`, { headers: { authorization: 'Bearer t' } }) as any)
  expect(down.status).toBe(502)
})
