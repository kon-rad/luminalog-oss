// TEMPORARY. Delete with src/routes/vaultMigrationRun.ts.

import { randomUUID } from 'node:crypto'
import type { AddressInfo } from 'node:net'
import type { Server } from 'node:http'
import { inspect } from 'node:util'
import express, { type NextFunction, type Request, type Response } from 'express'
import { afterEach, describe, expect, it, vi } from 'vitest'

vi.mock('../config', () => ({
  config: {
    AWS_S3_BUCKET: 'test-bucket',
    AWS_REGION: 'us-east-1',
    AWS_ACCESS_KEY_ID: 'AKIDEXAMPLE',
    AWS_SECRET_ACCESS_KEY: 'not-a-real-secret',
  },
}))
// The test token is the uid itself, so each request picks its caller.
vi.mock('../middleware/firebaseAuth', () => ({
  db: {},
  firebaseAuth: (req: any, res: any, next: any) => {
    const auth = req.headers.authorization as string | undefined
    if (!auth?.startsWith('Bearer ')) return res.status(401).json({ error: 'Missing authorization header' })
    req.uid = auth.slice(7)
    next()
  },
}))

import { createVaultRouter } from './vault'
import { createVaultMigrationRunRouter } from './vaultMigrationRun'
import { MemoryCatalogStore } from '../services/vault/catalogStore.memory'
import type { CatalogStore } from '../services/vault/catalogStore'
import { createFirestoreFence } from '../services/vault/migrationState'
import { MigrationRunner, RUN_STAGES } from '../services/vault/migrationRunner/runner.ts'
import {
  FakeFirestore, FakeS3, TEST_KEY_BASE64, TEST_KEY_BYTES, WRONG_KEY_BASE64, seedAccount,
} from '../services/vault/migrationRunner/testSupport.ts'

const UID = 'synthetic-user-1'
const servers: Server[] = []

afterEach(async () => {
  vi.restoreAllMocks()
  await Promise.all(servers.splice(0).map((s) => new Promise((r) => s.close(r))))
})

interface Harness {
  db: FakeFirestore
  s3: FakeS3
  catalog: MemoryCatalogStore
  runner: MigrationRunner
  call(method: string, uid: string | null, body?: unknown, raw?: string): Promise<{ status: number; body: any }>
  old(uid: string, body: unknown): Promise<{ status: number; body: any }>
}

/** The application as src/index.ts builds it: this router first, then the JSON parser, then the logging backstop. */
async function harness(options: { store?: CatalogStore | null; allow?: string[] } = {}): Promise<Harness> {
  const db = new FakeFirestore()
  const s3 = new FakeS3()
  const catalog = new MemoryCatalogStore()
  await seedAccount(db, s3, UID)
  const getStore = () => (options.store === undefined ? catalog : options.store)
  const fence = createFirestoreFence(db as never)
  const allowList = new Set(options.allow ?? [UID])
  const runner = new MigrationRunner({
    getStore, fence, allowList, firestore: db, sdk: db.sdk, s3: s3.client, bucket: 'test-bucket',
    tuning: { pageSize: 5, recordsPerCommit: 8 },
  })
  const app = express()
  app.use('/v1/vault/migration/run', createVaultMigrationRunRouter({ runner }))
  app.use(express.json({ limit: '10mb' }))
  app.use('/v1/vault', createVaultRouter({ getStore, fence, migrationAllowList: allowList }))
  app.use((err: unknown, _req: Request, res: Response, _next: NextFunction) => {
    console.error('[express]', err)
    if (!res.headersSent) res.status(500).json({ error: 'Internal error' })
  })
  const server = await new Promise<Server>((resolve) => {
    const s = app.listen(0, '127.0.0.1', () => resolve(s))
  })
  servers.push(server)
  const origin = `http://127.0.0.1:${(server.address() as AddressInfo).port}`
  const send = async (path: string, method: string, uid: string | null, body?: unknown, raw?: string) => {
    const res = await fetch(`${origin}${path}`, {
      method,
      headers: {
        ...(uid ? { authorization: `Bearer ${uid}` } : {}),
        ...(body !== undefined || raw !== undefined ? { 'content-type': 'application/json' } : {}),
        'x-argo-vault-format': '1',
        'x-argo-device-id': 'test-device',
      },
      body: raw ?? (body === undefined ? undefined : JSON.stringify(body)),
    })
    const text = await res.text()
    return { status: res.status, body: text ? JSON.parse(text) : null }
  }
  return {
    db, s3, catalog, runner,
    call: (method, uid, body, raw) => send('/v1/vault/migration/run', method, uid, body, raw),
    old: (uid, body) => send('/v1/vault/migration', 'POST', uid, body),
  }
}

/** Everything written to the console or to the process streams while `work` runs. */
async function captured(work: () => Promise<void>): Promise<string> {
  const lines: string[] = []
  const keep = (...args: unknown[]): void => {
    lines.push(args.map((a) => (typeof a === 'string' ? a : inspect(a, { depth: 12, showHidden: true, maxStringLength: null, maxArrayLength: null }))).join(' '))
  }
  for (const level of ['log', 'error', 'warn', 'info', 'debug', 'trace'] as const) vi.spyOn(console, level).mockImplementation(keep)
  const stream = (chunk: unknown): boolean => {
    lines.push(typeof chunk === 'string' ? chunk : Buffer.from(chunk as Uint8Array).toString('latin1'))
    return true
  }
  vi.spyOn(process.stdout, 'write').mockImplementation(stream as never)
  vi.spyOn(process.stderr, 'write').mockImplementation(stream as never)
  try {
    await work()
  } finally {
    vi.restoreAllMocks()
  }
  return lines.join('\n')
}

function expectNoKey(output: string, base64: string): void {
  const bytes = Buffer.from(base64, 'base64')
  for (const form of [base64, base64.replace(/=+$/, ''), bytes.toString('base64url'), bytes.toString('hex'), bytes.toString('latin1')]) {
    expect(output.includes(form)).toBe(false)
  }
}

describe('POST and GET /v1/vault/migration/run', () => {
  it('needs a signed-in caller', async () => {
    const h = await harness()
    expect((await h.call('GET', null)).status).toBe(401)
    expect((await h.call('POST', null, { dataKey: TEST_KEY_BASE64() })).status).toBe(401)
  })

  it('starts a run with 202, reports progress in the agreed shape and ends done', async () => {
    vi.spyOn(console, 'log').mockImplementation(() => {})
    const h = await harness()
    const idle = await h.call('GET', UID)
    expect(idle).toEqual({ status: 200, body: { runId: null, state: 'idle', stage: 'starting', done: 0, total: 0, error: null, dryRun: false } })

    const started = await h.call('POST', UID, { dataKey: TEST_KEY_BASE64() })
    expect(started.status).toBe(202)
    expect(Object.keys(started.body).sort()).toEqual(['runId', 'state'])
    expect(started.body.state).toBe('running')
    expect(started.body.runId).toMatch(/^[0-9a-f-]{36}$/)

    // The same call while it works answers with the same run.
    const again = await h.call('POST', UID, { dataKey: TEST_KEY_BASE64() })
    expect(again).toEqual({ status: 202, body: { runId: started.body.runId, state: 'running' } })

    const during = await h.call('GET', UID)
    expect(Object.keys(during.body).sort()).toEqual(['done', 'dryRun', 'error', 'runId', 'stage', 'state', 'total'])
    expect(during.body.runId).toBe(started.body.runId)
    expect(RUN_STAGES).toContain(during.body.stage)

    await h.runner.settled()
    const end = await h.call('GET', UID)
    expect(end.body).toEqual({ runId: started.body.runId, state: 'done', stage: 'switching', done: 0, total: 0, error: null, dryRun: false })
    expect(await h.catalog.getAccount(UID)).toMatchObject({ backend: 'vault' })

    expect(await h.call('POST', UID, { dataKey: TEST_KEY_BASE64() })).toEqual({ status: 409, body: { error: 'already_on_vault' } })
  })

  it('a dry run answers 202 and writes nothing', async () => {
    vi.spyOn(console, 'log').mockImplementation(() => {})
    const h = await harness()
    const started = await h.call('POST', UID, { dataKey: TEST_KEY_BASE64(), dryRun: true })
    expect(started.status).toBe(202)
    await h.runner.settled()
    expect((await h.call('GET', UID)).body).toMatchObject({ runId: started.body.runId, state: 'done', dryRun: true, error: null })
    expect(h.s3.puts).toEqual([])
    expect(h.db.writes).toEqual([])
    expect(await h.catalog.getAccount(UID)).toBeNull()
  })

  it('refuses with the agreed codes', async () => {
    const notAllowed = await harness({ allow: [] })
    expect(await notAllowed.call('POST', UID, { dataKey: TEST_KEY_BASE64() })).toEqual({ status: 403, body: { error: 'migration_not_allowed' } })
    expect(await notAllowed.call('GET', UID)).toEqual({ status: 403, body: { error: 'migration_not_allowed' } })
    // The allow list is checked before the body is.
    expect(await notAllowed.call('POST', UID, { dataKey: 'short' })).toEqual({ status: 403, body: { error: 'migration_not_allowed' } })

    const noDatabase = await harness({ store: null })
    expect(await noDatabase.call('POST', UID, { dataKey: TEST_KEY_BASE64() })).toEqual({ status: 503, body: { error: 'vault_unavailable' } })
    expect(await noDatabase.call('GET', UID)).toEqual({ status: 503, body: { error: 'vault_unavailable' } })

    const h = await harness()
    for (const body of [{}, { dataKey: 'short' }, { dataKey: 12 }, { dataKey: TEST_KEY_BASE64(), dryRun: 'yes' }, [], { dataKey: TEST_KEY_BYTES().toString('hex') }]) {
      expect(await h.call('POST', UID, body)).toEqual({ status: 400, body: { error: 'invalid_request' } })
    }
    expect(await h.call('POST', UID, { dataKey: WRONG_KEY_BASE64() })).toEqual({ status: 400, body: { error: 'data_key_rejected' } })
    expect(h.s3.puts).toEqual([])
    expect(h.db.writes).toEqual([])
    expect(await h.catalog.getAccount(UID)).toBeNull()
  })

  it('never lets the data key reach a log, for a good run, a wrong key and a body that does not parse', async () => {
    const h = await harness()
    const key = TEST_KEY_BASE64()
    const wrong = WRONG_KEY_BASE64()
    const responses: string[] = []
    const output = await captured(async () => {
      // A body the JSON parser rejects: its error object carries the raw text.
      const broken = await h.call('POST', UID, undefined, `{"dataKey":"${key}",`)
      expect(broken).toEqual({ status: 400, body: { error: 'invalid_request' } })
      // A body over the size limit.
      const large = await h.call('POST', UID, { dataKey: key, padding: 'p'.repeat(4096) })
      expect(large).toEqual({ status: 400, body: { error: 'invalid_request' } })
      const refused = await h.call('POST', UID, { dataKey: wrong })
      expect(refused.status).toBe(400)
      const started = await h.call('POST', UID, { dataKey: key })
      expect(started.status).toBe(202)
      await h.runner.settled()
      const end = await h.call('GET', UID)
      expect(end.body.state).toBe('done')
      responses.push(JSON.stringify([broken, large, refused, started, end]))
    })
    // The run did log its one summary line, so the capture works.
    expect(output).toMatch(/\[vault-migration\] run ended: switched reads=\d+ puts=\d+/)
    expectNoKey(output, key)
    expectNoKey(output, wrong)
    expectNoKey(responses.join(''), key)
    expectNoKey(responses.join(''), wrong)
    // Nor is it kept anywhere durable: not in the catalog, not in storage, not in Firestore.
    const run = await h.catalog.getMigrationRun(UID, (await h.call('GET', UID)).body.runId)
    expectNoKey(JSON.stringify([run, await h.catalog.getAccount(UID), h.db.writes]), key)
    for (const object of h.s3.objects.values()) expectNoKey(Buffer.from(object.bytes).toString('latin1'), key)
  })

  it('a failed run logs codes only, and the key is not in the failure', async () => {
    const h = await harness()
    const key = TEST_KEY_BASE64()
    h.s3.before = (op) => {
      if (op === 'PutObjectCommand') throw Object.assign(new Error(`rejected ${key}`), { $metadata: { httpStatusCode: 500 } })
    }
    let end: any
    const output = await captured(async () => {
      expect((await h.call('POST', UID, { dataKey: key })).status).toBe(202)
      await h.runner.settled()
      end = (await h.call('GET', UID)).body
    })
    expect(end.state).toBe('failed')
    expect(end.error).toMatch(/Storage did not answer as expected/)
    expectNoKey(output + JSON.stringify(end), key)
    expectNoKey(JSON.stringify(await h.catalog.getMigrationRun(UID, end.runId)), key)
  })

  it('leaves the older migration actions working beside it', async () => {
    const h = await harness()
    const runId = randomUUID()
    const started = await h.old(UID, { action: 'start', runId })
    expect(started.status).toBe(200)
    expect(started.body).toMatchObject({ backend: 'firestore', runId, runState: 'copying' })
    expect((await h.old(UID, { action: 'fail', runId, error: 'test' })).body).toMatchObject({ runState: 'failed' })
    expect((await h.old('someone-else', { action: 'start', runId: randomUUID() })).status).toBe(403)
  })
})
