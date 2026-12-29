import { readdirSync } from 'node:fs'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'
import { afterEach, expect, it, vi } from 'vitest'
vi.mock('next/server', () => ({
  NextResponse: class extends Response {
    static json(body: unknown, init?: ResponseInit) {
      return new Response(JSON.stringify(body), { ...init, headers: { 'content-type': 'application/json' } })
    }
  },
}))
import { POST as markdown } from '../markdown/route'
import { POST as migration } from './route'
import { POST as objectUrls } from '../object-urls/route'
import { POST as revisions } from '../revisions/route'
afterEach(() => vi.unstubAllGlobals())

const BASE = 'https://fixture/api/vault'
const RUN = '0f0e0d0c-1111-4222-8333-444455556666'

function upstreamOk(body = '{"ok":true}') {
  const upstream = vi.fn().mockResolvedValue(new Response(body, { status: 200, headers: { 'content-type': 'application/json' } }))
  vi.stubGlobal('fetch', upstream)
  return upstream
}

const request = (url: string, headers: Record<string, string>, body: string) =>
  new Request(url, { method: 'POST', headers, body }) as any

it('there is exactly one proxy per API route', () => {
  const root = join(dirname(fileURLToPath(import.meta.url)), '..')
  const routes = (readdirSync(root, { recursive: true }) as string[])
    .filter((file) => file.endsWith('route.ts'))
    .map((file) => relative('.', dirname(file)).split('\\').join('/'))
    .sort()
  // `migration/run` is the temporary server-side migration: remove it here when its route is deleted.
  expect(routes).toEqual(['account', 'changes', 'files', 'index', 'items', 'markdown', 'migration', 'migration/run', 'object-urls', 'revisions', 'timeline'])
})

it('refuses a migration action without a token and calls nothing', async () => {
  const upstream = upstreamOk()
  const response = await migration(request(`${BASE}/migration`, { 'x-argo-device-id': 'd1' }, '{}'))
  expect(response.status).toBe(401)
  expect(upstream).not.toHaveBeenCalled()
})

it('forwards a migration action with the token, the device, the vault format and the body, and nothing else', async () => {
  const upstream = upstreamOk('{"backend":"firestore"}')
  const body = JSON.stringify({ action: 'start', runId: RUN })
  const response = await migration(
    request(
      `${BASE}/migration?uid=someone-else`,
      { authorization: 'Bearer t', cookie: 'session=1', 'x-ai-provider': 'x', 'x-argo-device-id': 'dev-1', 'x-argo-vault-format': '1' },
      body,
    ),
  )
  expect(response.status).toBe(200)
  expect(response.headers.get('cache-control')).toBe('no-store')
  const [url, init] = upstream.mock.calls[0]
  expect(url).toMatch(/\/v1\/vault\/migration$/)
  expect(init.method).toBe('POST')
  expect(init.body).toBe(body)
  expect(init.headers).toEqual({
    authorization: 'Bearer t', 'content-type': 'application/json', 'x-argo-vault-format': '1', 'x-argo-device-id': 'dev-1',
  })
})

it('passes the allow-list refusal through unchanged', async () => {
  const refusal = '{"error":"migration_not_allowed"}'
  vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response(refusal, { status: 403 })))
  const response = await migration(request(`${BASE}/migration`, { authorization: 'Bearer t', 'x-argo-device-id': 'dev-1' }, '{}'))
  expect(response.status).toBe(403)
  expect(await response.text()).toBe(refusal)
})

it('the migrator commits through the same revisions proxy as the sync engine, run ID in the body', async () => {
  const upstream = upstreamOk('{"committed":true}')
  const body = JSON.stringify({ revision: 1, migrationRunId: RUN })
  await revisions(
    request(`${BASE}/revisions`, { authorization: 'Bearer t', 'x-argo-device-id': 'dev-1', 'x-argo-vault-format': '1' }, body),
  )
  const [url, init] = upstream.mock.calls[0]
  expect(url).toMatch(/\/v1\/vault\/revisions$/)
  expect(init.body).toBe(body)
  expect(init.headers).toEqual({
    authorization: 'Bearer t', 'content-type': 'application/json', 'x-argo-vault-format': '1', 'x-argo-device-id': 'dev-1',
  })
})

it('the migrator asks for object URLs through the same proxy, run ID in the body and format in the header', async () => {
  const upstream = upstreamOk('{"objects":[]}')
  const body = JSON.stringify({ objects: [{ key: 'vault/vault.json', op: 'put' }], migrationRunId: RUN })
  const response = await objectUrls(
    request(`${BASE}/object-urls?runId=ignored`, { authorization: 'Bearer t', 'x-argo-vault-format': '1' }, body),
  )
  expect(response.status).toBe(200)
  const [url, init] = upstream.mock.calls[0]
  expect(url).toMatch(/\/v1\/vault\/object-urls$/)
  expect(init.body).toBe(body)
  expect(init.headers).toEqual({ authorization: 'Bearer t', 'content-type': 'application/json', 'x-argo-vault-format': '1' })
})

it('answers 502 when the API cannot be reached', async () => {
  vi.stubGlobal('fetch', vi.fn().mockRejectedValue(new Error('down')))
  const quiet = vi.spyOn(console, 'error').mockImplementation(() => {})
  const response = await migration(request(`${BASE}/migration`, { authorization: 'Bearer t', 'x-argo-device-id': 'dev-1' }, '{}'))
  expect(response.status).toBe(502)
  quiet.mockRestore()
})

it('forwards a bound Markdown request without cookies, account overrides or device headers', async () => {
  const upstream = upstreamOk('{"keys":[]}')
  const body = JSON.stringify({ op: 'list', format: 'argo-md/1', storageGeneration: 3, vaultId: RUN })
  const response = await markdown(request(BASE + '/markdown?uid=other',
    { authorization: 'Bearer fixture', cookie: 'ignored', 'x-argo-device-id': 'ignored' }, body))
  expect(response.status).toBe(200)
  const [url, init] = upstream.mock.calls[0]
  expect(url).toMatch(/\/v1\/vault\/markdown$/)
  expect(init.body).toBe(body)
  expect(init.headers).toEqual({ authorization: 'Bearer fixture', 'content-type': 'application/json' })
})
