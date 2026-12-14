import { afterEach, expect, it, vi } from 'vitest'
vi.mock('next/server', () => ({
  NextResponse: class extends Response {
    static json(body: unknown, init?: ResponseInit) {
      return new Response(JSON.stringify(body), { ...init, headers: { 'content-type': 'application/json' } })
    }
  },
}))
import { POST as migration } from './route'
import { POST as objectUrls } from './object-urls/route'
import { POST as revisions } from './revisions/route'
afterEach(() => vi.unstubAllGlobals())

const BASE = 'https://fixture/api/vault/migration'
const RUN = '0f0e0d0c-1111-4222-8333-444455556666'

function upstreamOk(body = '{"ok":true}') {
  const upstream = vi.fn().mockResolvedValue(new Response(body, { status: 200, headers: { 'content-type': 'application/json' } }))
  vi.stubGlobal('fetch', upstream)
  return upstream
}

const request = (url: string, headers: Record<string, string>, body: string) =>
  new Request(url, { method: 'POST', headers, body }) as any

it('refuses every route without a token and calls nothing', async () => {
  const upstream = upstreamOk()
  for (const [post, url] of [[migration, BASE], [revisions, `${BASE}/revisions`], [objectUrls, `${BASE}/object-urls?runId=${RUN}`]] as const) {
    const response = await post(request(url, { 'x-argo-device-id': 'd1' }, '{}'))
    expect(response.status).toBe(401)
  }
  expect(upstream).not.toHaveBeenCalled()
})

it('forwards a migration action with the token, the device and the vault format, and nothing else', async () => {
  const upstream = upstreamOk('{"backend":"firestore"}')
  const body = JSON.stringify({ action: 'start', runId: RUN })
  const response = await migration(request(BASE, { authorization: 'Bearer t', cookie: 'session=1', 'x-argo-device-id': 'dev-1', 'x-argo-vault-format': '9' }, body))
  expect(response.status).toBe(200)
  expect(response.headers.get('cache-control')).toBe('no-store')
  const [url, init] = upstream.mock.calls[0]
  expect(url).toMatch(/\/v1\/vault\/migration$/)
  expect(init.body).toBe(body)
  expect(init.headers).toEqual({
    authorization: 'Bearer t', 'content-type': 'application/json', 'x-argo-vault-format': '1', 'x-argo-device-id': 'dev-1',
  })
})

it('passes the allow-list refusal through unchanged', async () => {
  const refusal = '{"error":"migration_not_allowed"}'
  vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response(refusal, { status: 403 })))
  const response = await migration(request(BASE, { authorization: 'Bearer t', 'x-argo-device-id': 'dev-1' }, '{}'))
  expect(response.status).toBe(403)
  expect(await response.text()).toBe(refusal)
})

it('refuses a missing or malformed device ID', async () => {
  const upstream = upstreamOk()
  expect((await migration(request(BASE, { authorization: 'Bearer t' }, '{}'))).status).toBe(400)
  expect((await revisions(request(`${BASE}/revisions`, { authorization: 'Bearer t', 'x-argo-device-id': 'a b' }, '{}'))).status).toBe(400)
  expect(upstream).not.toHaveBeenCalled()
})

it('forwards a revision commit to the revisions route', async () => {
  const upstream = upstreamOk('{"committed":true}')
  const body = JSON.stringify({ revision: 1, migrationRunId: RUN })
  await revisions(request(`${BASE}/revisions`, { authorization: 'Bearer t', 'x-argo-device-id': 'dev-1' }, body))
  const [url, init] = upstream.mock.calls[0]
  expect(url).toMatch(/\/v1\/vault\/revisions$/)
  expect(init.body).toBe(body)
})

it('names the run and the vault format on an object URL request', async () => {
  const upstream = upstreamOk('{"objects":[]}')
  const body = JSON.stringify({ objects: [{ key: 'vault/vault.json', op: 'put' }], migrationRunId: 'client-value-is-replaced' })
  const response = await objectUrls(request(`${BASE}/object-urls?runId=${RUN}`, { authorization: 'Bearer t' }, body))
  expect(response.status).toBe(200)
  const [url, init] = upstream.mock.calls[0]
  expect(url).toMatch(/\/v1\/vault\/object-urls$/)
  expect(JSON.parse(init.body)).toEqual({ objects: [{ key: 'vault/vault.json', op: 'put' }], migrationRunId: RUN })
  expect(init.headers).toEqual({ authorization: 'Bearer t', 'content-type': 'application/json', 'x-argo-vault-format': '1' })
})

it('refuses an object URL request without a valid run ID or with a body that is not an object', async () => {
  const upstream = upstreamOk()
  expect((await objectUrls(request(`${BASE}/object-urls`, { authorization: 'Bearer t' }, '{"objects":[]}'))).status).toBe(400)
  expect((await objectUrls(request(`${BASE}/object-urls?runId=nope`, { authorization: 'Bearer t' }, '{"objects":[]}'))).status).toBe(400)
  expect((await objectUrls(request(`${BASE}/object-urls?runId=${RUN}`, { authorization: 'Bearer t' }, '[1]'))).status).toBe(400)
  expect((await objectUrls(request(`${BASE}/object-urls?runId=${RUN}`, { authorization: 'Bearer t' }, 'not json'))).status).toBe(400)
  expect(upstream).not.toHaveBeenCalled()
})

it('answers 502 when the API cannot be reached', async () => {
  vi.stubGlobal('fetch', vi.fn().mockRejectedValue(new Error('down')))
  const quiet = vi.spyOn(console, 'error').mockImplementation(() => {})
  const response = await migration(request(BASE, { authorization: 'Bearer t', 'x-argo-device-id': 'dev-1' }, '{}'))
  expect(response.status).toBe(502)
  quiet.mockRestore()
})
