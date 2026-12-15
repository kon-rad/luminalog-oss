import net from 'node:net'
import type { AddressInfo } from 'node:net'
import { vi, describe, it, expect, beforeAll, afterAll } from 'vitest'

// Boots the real app (src/index.ts) with no journal database configured, the
// state production is in today, and checks that it starts, that existing routes
// answer as before and that the vault routes answer "firestore" or 503.
//
// Only Firebase Admin is replaced. The token is the uid.
vi.mock('firebase-admin', () => {
  const admin = {
    apps: [] as unknown[],
    initializeApp: vi.fn(),
    credential: { cert: vi.fn(() => ({})) },
    firestore: Object.assign(vi.fn(() => ({ collection: vi.fn() })), { FieldValue: {}, Timestamp: {} }),
    auth: vi.fn(() => ({
      verifyIdToken: vi.fn(async (token: string) => {
        if (!token.startsWith('uid:')) throw new Error('bad token')
        return { uid: token.slice(4) }
      }),
    })),
  }
  return { default: admin, ...admin }
})

const REQUIRED = {
  FIREBASE_SERVICE_ACCOUNT_JSON: '{}',
  TOGETHER_AI_API_KEY: 'test',
  AWS_ACCESS_KEY_ID: 'AKIDEXAMPLE',
  AWS_SECRET_ACCESS_KEY: 'not-a-real-secret',
  AWS_S3_BUCKET: 'test-bucket',
  REVENUECAT_WEBHOOK_SECRET: 'test',
}

const realListen = net.Server.prototype.listen
let base = ''
let server: net.Server | undefined
const saved: Record<string, string | undefined> = {}

beforeAll(async () => {
  const env: Record<string, string> = {
    ...REQUIRED,
    HOST: '127.0.0.1',
    PORT: '0',
    // Set and empty, so a local dotenv file cannot fill them in.
    JOURNAL_DATABASE_URL: '',
    VAULT_MIGRATION_UIDS: '',
  }
  for (const [key, value] of Object.entries(env)) {
    saved[key] = process.env[key]
    process.env[key] = value
  }
  // index.ts does not export the app, so the listening server is caught here.
  const listen = vi.spyOn(net.Server.prototype, 'listen').mockImplementation(function (this: net.Server, ...args: any[]) {
    server = this
    return (realListen as any).apply(this, args)
  })
  await import('../index.js')
  listen.mockRestore()
  expect(server).toBeDefined()
  if (!server!.listening) await new Promise((r) => server!.once('listening', r))
  base = `http://127.0.0.1:${(server!.address() as AddressInfo).port}`
}, 60_000)

afterAll(async () => {
  if (server) await new Promise((r) => server!.close(r))
  for (const [key, value] of Object.entries(saved)) {
    if (value === undefined) delete process.env[key]
    else process.env[key] = value
  }
})

async function call(method: string, path: string, uid?: string, body?: unknown) {
  const res = await fetch(base + path, {
    method,
    headers: {
      ...(uid ? { authorization: `Bearer uid:${uid}` } : {}),
      ...(body === undefined ? {} : { 'content-type': 'application/json' }),
    },
    body: body === undefined ? undefined : JSON.stringify(body),
  })
  const text = await res.text()
  let json: any = null
  try { json = JSON.parse(text) } catch { /* not JSON */ }
  return { status: res.status, body: json }
}

describe('app boot with JOURNAL_DATABASE_URL unset', () => {
  it('starts and serves existing routes as before', async () => {
    const health = await call('GET', '/health')
    // The health route reports the vector store, which no test starts: it answers
    // ok when one happens to run on this machine and degraded otherwise.
    expect([200, 503]).toContain(health.status)
    expect(['ok', 'degraded']).toContain(health.body.status)
    // An existing authenticated route still rejects a request with no token.
    expect((await call('POST', '/v1/media/upload-urls', undefined, {})).status).toBe(401)
    expect((await call('GET', '/v1/no-such-route')).status).toBe(404)
  })

  it('answers firestore on the vault account route', async () => {
    expect((await call('GET', '/v1/vault/account')).status).toBe(401)
    expect(await call('GET', '/v1/vault/account', 'u1'))
      .toEqual({ status: 200, body: { backend: 'firestore', migrationState: 'none' } })
  })

  it('answers 503 vault_unavailable on every other vault route, after checking the token', async () => {
    expect((await call('POST', '/v1/vault/object-urls', undefined, { objects: [] })).status).toBe(401)
    expect((await call('GET', '/v1/vault/changes')).status).toBe(401)
    expect((await call('POST', '/v1/vault/migration/run', undefined, {})).status).toBe(401)
    for (const [method, path, body] of [
      ['POST', '/v1/vault/object-urls', { objects: [{ key: 'vault/current', op: 'get' }] }],
      ['POST', '/v1/vault/revisions', {}],
      ['GET', '/v1/vault/changes', undefined],
      ['GET', '/v1/vault/timeline', undefined],
      ['GET', '/v1/vault/items?ids=a', undefined],
      ['POST', '/v1/vault/migration', { action: 'fence', runId: '7b1d6c1e-0000-4000-8000-000000000000' }],
      // Temporary server-side migration: delete these two with routes/vaultMigrationRun.ts.
      ['POST', '/v1/vault/migration/run', { dataKey: 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=' }],
      ['GET', '/v1/vault/migration/run', undefined],
    ] as const) {
      const res = await call(method, path, 'u1', body)
      expect([path, res.status, res.body]).toEqual([path, 503, { error: 'vault_unavailable' }])
    }
  })
})
