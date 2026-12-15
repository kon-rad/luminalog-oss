// The migration as the screen runs it, against the API routes of this branch.
//
// Everything is in this process or on loopback:
//   browser code   the migrator, the HTTP migration client, the signed URL store
//   web proxies    the Next route handlers under /api/vault
//   API            the server's own /v1/vault router on 127.0.0.1, with its
//                  in-memory catalog and the real URL presigner (fake keys)
//   storage        an in-memory stand-in for the bucket that enforces the
//                  conditions a signed put carries
//   Firestore      the in-memory source of the migrator's own tests
//
// It also records what the browser sends to storage, which is what the bucket's
// CORS rule has to allow.

import { createRequire } from 'node:module'
import type { AddressInfo } from 'node:net'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest'
import { liveRecords, readVault } from '@argo/vault'
import { SignedUrlObjectStore } from '@/lib/vault/storage/signedUrlStore'
import { CLIENT_FORMAT_VERSION } from '@/lib/vault/sync/catalogClient'
import {
  countVault,
  createHttpMigrationApi,
  createMigrator,
  MigrationNotAllowed,
  type MigrationReport,
  type ProgressEvent,
} from '../../../../../../packages/argo-vault-migrate/src/index.ts'
import { MemorySource } from '../../../../../../packages/argo-vault-migrate/test/support/backend.ts'
import { buildSeed, type Seed } from '../../../../../../packages/argo-vault-migrate/test/support/seed.ts'
import { checkAvailability, fetchAccount, localCheckpointStore, type KeyValue } from './local'
import { applyEvent, endOf, stageRows, startProgress } from './stages'

vi.mock('next/server', () => ({
  NextResponse: class extends Response {
    static json(body: unknown, init?: ResponseInit) {
      return new Response(JSON.stringify(body), { ...init, headers: { 'content-type': 'application/json' } })
    }
  },
}))
// Static fake credentials: the real presigner runs, nothing is sent to a cloud.
vi.mock('../../../../../../server/src/config', () => ({
  config: {
    AWS_S3_BUCKET: 'test-bucket',
    AWS_REGION: 'us-east-1',
    AWS_ACCESS_KEY_ID: 'AKIDEXAMPLE',
    AWS_SECRET_ACCESS_KEY: 'not-a-real-secret',
  },
}))
// The test token is the uid itself.
vi.mock('../../../../../../server/src/middleware/firebaseAuth', () => ({
  db: {},
  firebaseAuth: (req: { headers: Record<string, string>; uid?: string }, res: { status: (n: number) => { json: (b: unknown) => void } }, next: () => void) => {
    const auth = req.headers.authorization
    if (!auth?.startsWith('Bearer ')) return res.status(401).json({ error: 'Missing authorization header' })
    req.uid = auth.slice(7)
    next()
  },
}))

/* eslint-disable @typescript-eslint/no-explicit-any */
const HERE = dirname(fileURLToPath(import.meta.url))
const REPO = resolve(HERE, '..', '..', '..', '..', '..', '..')
const SERVER = join(REPO, 'server')
const load = (path: string): Promise<any> => import(/* @vite-ignore */ pathToFileURL(path).href)

const OWNER = 'e2e-owner'
const STRANGER = 'e2e-stranger'
const DEVICE = '0f0e0d0c-1111-4222-8333-444455556666'

interface StorageCall { method: string; key: string; status: number; headers: string[] }

let server: { close: (done: () => void) => void }
let seed: Seed
let source: MemorySource
let fenceValues: string[]
const bucket = new Map<string, { bytes: Uint8Array; etag: string }>()
const storageCalls: StorageCall[] = []
const apiCalls: string[] = []
const realFetch = globalThis.fetch

function memoryStorage(): KeyValue {
  const held = new Map<string, string>()
  return {
    getItem: (key) => held.get(key) ?? null,
    setItem: (key, value) => void held.set(key, value),
    removeItem: (key) => void held.delete(key),
  }
}

/** The bucket, as far as a signed vault request can tell. */
async function storage(url: URL, init: RequestInit): Promise<Response> {
  const method = init.method ?? 'GET'
  const key = decodeURIComponent(url.pathname.slice(1))
  const sent = new Headers(init.headers)
  const names = [...sent.keys()].sort()
  const answer = (status: number, body: Uint8Array | null = null, etag?: string): Response => {
    storageCalls.push({ method, key, status, headers: names })
    const headers = new Headers()
    if (etag) headers.set('etag', etag)
    if (body) headers.set('content-length', String(body.length))
    return new Response(method === 'HEAD' ? null : (body as Uint8Array<ArrayBuffer> | null), { status, headers })
  }
  // A signed URL is the only credential. Anything that names another account is refused.
  if (!url.searchParams.get('X-Amz-Signature') || sent.has('authorization')) return answer(403)
  const signed = (url.searchParams.get('X-Amz-SignedHeaders') ?? '').split(';')
  // Every header the signature covers must arrive, and nothing else may.
  for (const name of signed) if (name !== 'host' && !sent.has(name)) return answer(403)
  for (const name of names) if (!signed.includes(name)) return answer(403)
  const held = bucket.get(key)
  if (method === 'GET' || method === 'HEAD') return held ? answer(200, held.bytes, held.etag) : answer(404)
  if (method !== 'PUT') return answer(405)
  if (sent.get('if-none-match') === '*' && held) return answer(412)
  if (sent.has('if-match') && sent.get('if-match') !== held?.etag) return answer(412)
  if (!sent.has('if-none-match') && !sent.has('if-match')) return answer(403)
  const bytes = new Uint8Array(init.body as Uint8Array)
  const etag = `"${Buffer.from(await crypto.subtle.digest('SHA-256', bytes)).toString('hex').slice(0, 32)}"`
  bucket.set(key, { bytes, etag })
  return answer(200, null, etag)
}

function client(uid: string, runId: string) {
  const getToken = async () => uid
  return {
    api: createHttpMigrationApi({ getToken, deviceId: DEVICE }),
    store: new SignedUrlObjectStore({
      account: uid,
      currentAccount: () => uid,
      getToken,
      formatVersion: CLIENT_FORMAT_VERSION,
      migrationRunId: runId,
    }),
    availability: (heldRun = false) =>
      checkAvailability(() => fetchAccount(getToken), createHttpMigrationApi({ getToken, deviceId: DEVICE }), heldRun),
    account: () => fetchAccount(getToken) as Promise<Record<string, unknown>>,
  }
}

beforeAll(async () => {
  const express = createRequire(join(SERVER, 'package.json'))('express')
  const { createVaultRouter } = await load(join(SERVER, 'src', 'routes', 'vault.ts'))
  const { MemoryCatalogStore } = await load(join(SERVER, 'src', 'services', 'vault', 'catalogStore.memory.ts'))
  const catalog = new MemoryCatalogStore()
  fenceValues = []
  const app = express()
  app.use(express.json({ limit: '2mb' }))
  app.use('/v1/vault', createVaultRouter({
    getStore: () => catalog,
    fence: { setJournalStore: async (_uid: string, value: string) => void fenceValues.push(value) },
    migrationAllowList: new Set([OWNER]),
  }))
  const listening = app.listen(0, '127.0.0.1')
  await new Promise((done) => listening.once('listening', done))
  server = listening
  process.env.API_URL = `http://127.0.0.1:${(listening.address() as AddressInfo).port}`

  // The proxies read API_URL when they load, so they load after it is set.
  const routes: Record<string, (req: Request) => Promise<Response>> = {
    'GET account': (await import('@/app/api/vault/account/route')).GET as any,
    'POST migration': (await import('@/app/api/vault/migration/route')).POST as any,
    'POST revisions': (await import('@/app/api/vault/revisions/route')).POST as any,
    'POST object-urls': (await import('@/app/api/vault/object-urls/route')).POST as any,
  }
  vi.stubGlobal('fetch', async (input: string | URL | Request, init: RequestInit = {}) => {
    const raw = typeof input === 'string' ? input : input instanceof URL ? input.href : input.url
    if (raw.startsWith('/api/vault/')) {
      const route = `${init.method ?? 'GET'} ${raw.slice('/api/vault/'.length).split('?')[0]}`
      const handler = routes[route]
      if (!handler) throw new Error(`The screen called a proxy this test does not know: ${route}`)
      apiCalls.push(route)
      return handler(new Request(`https://site.invalid${raw}`, init))
    }
    const url = new URL(raw)
    if (url.hostname === '127.0.0.1') return realFetch(input, init)
    if (url.hostname.endsWith('.amazonaws.com')) return storage(url, init)
    throw new Error(`Unexpected request to ${url.hostname}`)
  })

  seed = await buildSeed(OWNER, { extraEntries: 4, bigChatMessages: 60 })
  source = new MemorySource()
  for (const d of seed.docs) await source.set(d.path, d.id, d.data)
  // Existing media, where the old clients left it.
  for (const [ref, bytes] of seed.objects) bucket.set(`users/${OWNER}/${ref}`, { bytes, etag: `"media-${bucket.size}"` })
})

afterAll(async () => {
  vi.unstubAllGlobals()
  delete process.env.API_URL
  await source?.close()
  await new Promise<void>((done) => (server ? server.close(() => done()) : done()))
})

describe('migration screen against the API routes', () => {
  const events: ProgressEvent[] = []
  const local = memoryStorage()
  const runId = crypto.randomUUID()
  let clock = Date.UTC(2026, 11, 1)
  const migrator = (signal?: AbortSignal, onEvent?: (event: ProgressEvent) => void) => {
    const { api, store } = client(OWNER, runId)
    return createMigrator({
      uid: OWNER,
      reader: source.reader(),
      store,
      api,
      dek: seed.dek,
      now: () => (clock += 1000),
      runId,
      deviceId: DEVICE,
      checkpoints: localCheckpointStore(local),
      signal,
      onProgress: (event) => {
        events.push(event)
        onEvent?.(event)
      },
      options: { pageSize: 7, recordsPerCommit: 12, confirmFence: async () => true },
    })
  }

  it('hides the screen from an account that is not on the allow-list, and start answers 403', async () => {
    const stranger = client(STRANGER, crypto.randomUUID())
    expect(await stranger.availability()).toEqual({ state: 'hidden' })
    const refused = createMigrator({
      uid: STRANGER, reader: source.reader(), store: stranger.store, api: stranger.api, dek: seed.dek,
      now: () => clock, runId: crypto.randomUUID(), deviceId: DEVICE,
    })
    await expect(refused.migrate()).rejects.toBeInstanceOf(MigrationNotAllowed)
    expect(storageCalls).toEqual([])
  })

  it('shows the screen to an allowed account on Firestore', async () => {
    const owner = client(OWNER, runId)
    const account = await owner.account()
    expect(account).toMatchObject({ backend: 'firestore', migrationState: 'none' })
    const availability = await owner.availability()
    expect(availability).toMatchObject({ state: 'available', migrationState: 'none' })
    // `migrationAllowed` decides when the account route sends it; the probe decides otherwise.
    expect(availability).toMatchObject({ decidedBy: typeof account.migrationAllowed === 'boolean' ? 'account' : 'probe' })
  })

  it('a dry run reads everything, writes nothing and never calls the migration route', async () => {
    const callsBefore = apiCalls.length
    const report = await migrator().dryRun()
    expect(report.outcome).toBe('dry-run')
    expect(report.blockers).toEqual([])
    expect(report.source).toEqual(seed.counts)
    expect(report.media.missing).toEqual([])
    expect(storageCalls.filter((c) => c.method === 'PUT')).toEqual([])
    expect(new Set(storageCalls.map((c) => c.method))).toEqual(new Set(['HEAD']))
    expect(apiCalls.slice(callsBefore).filter((c) => c !== 'POST object-urls')).toEqual([])
    events.length = 0
  })

  let stopped: MigrationReport

  it('stops part way and leaves a run the screen can show again after a reload', async () => {
    const controller = new AbortController()
    let commits = 0
    stopped = await migrator(controller.signal, (event) => {
      if (event.phase === 'copy' && event.step === 'checkpoint' && ++commits === 2) controller.abort()
    }).migrate()
    expect(stopped.outcome).toBe('aborted')
    expect((await client(OWNER, runId).account()).backend).toBe('firestore')
    // What a reloaded page sees: still allowed, a run in the copying state, a stored checkpoint.
    const availability = await client(OWNER, runId).availability()
    expect(availability).toMatchObject({ state: 'available', migrationState: 'copying' })
    const checkpoint = await localCheckpointStore(local).load(OWNER)
    expect(checkpoint).toMatchObject({ phase: 'copy' })
    expect(checkpoint!.revision).toBeGreaterThan(0)
  })

  it('continues the same run to the switch, with every stage reported in order', async () => {
    const seen = events.length
    const report = await migrator().migrate()
    expect(report.error).toBeUndefined()
    expect(report.blockers).toEqual([])
    expect(report.outcome).toBe('switched')
    expect(report.source).toEqual(seed.counts)
    expect(report.vault).toEqual(seed.counts)
    // The continued run did not start the copy again.
    expect(report.firestoreReads.cumulative).toBeGreaterThan(report.firestoreReads.thisRun)
    expect(fenceValues[0]).toBeDefined()

    let progress = startProgress('migrate')
    const reached: number[] = []
    for (const event of events.slice(seen)) {
      progress = applyEvent(progress, event)
      reached.push(progress.completed)
    }
    expect([...reached].sort((a, b) => a - b)).toEqual(reached)
    expect(new Set(reached)).toEqual(new Set([0, 1, 2, 3, 4, 5, 6, 7]))
    expect(stageRows(progress, endOf(report, false)).every((row) => row.state === 'done')).toBe(true)

    const account = await client(OWNER, runId).account()
    expect(account).toMatchObject({ backend: 'vault', migrationState: 'switched', storageGeneration: 1, headRevision: report.vaultRevision })
    // After the switch the screen is hidden, except in the browser that holds the run.
    expect(await client(OWNER, runId).availability()).toEqual({ state: 'hidden' })
    expect(await client(OWNER, runId).availability(true)).toMatchObject({ state: 'switched' })
  })

  it('leaves a vault that a fresh signed URL store reads back complete', async () => {
    const reader = new SignedUrlObjectStore({ account: OWNER, currentAccount: () => OWNER, getToken: async () => OWNER, storageGeneration: 1 })
    const snapshot = await readVault(reader, seed.dek)
    expect(countVault(snapshot.state)).toEqual(seed.counts)
    const ids = new Set(liveRecords(snapshot.state).map((r) => r.id))
    for (const id of seed.entries.keys()) expect(ids.has(id), id).toBe(true)
    for (const id of seed.chats.keys()) expect(ids.has(id), id).toBe(true)
    // Media stayed where it was: nothing was written outside vault/.
    const written = storageCalls.filter((c) => c.method === 'PUT' && c.status === 200).map((c) => c.key)
    expect(written.length).toBeGreaterThan(5)
    expect(written.every((key) => key.startsWith(`users/${OWNER}/vault/`))).toBe(true)
  })

  it('sends storage only the methods and headers the bucket CORS rule has to allow', () => {
    const byMethod = new Map<string, Set<string>>()
    for (const call of storageCalls) {
      const names = byMethod.get(call.method) ?? new Set<string>()
      for (const name of call.headers) names.add(name)
      byMethod.set(call.method, names)
    }
    expect([...byMethod.keys()].sort()).toEqual(['GET', 'HEAD', 'PUT'])
    expect([...byMethod.get('GET')!]).toEqual([])
    expect([...byMethod.get('HEAD')!]).toEqual([])
    expect([...byMethod.get('PUT')!].sort()).toEqual(['content-type', 'if-match', 'if-none-match'])
    // A missing object must answer 404. The run asked for objects that did not exist yet.
    expect(storageCalls.some((c) => c.method === 'GET' && c.status === 404)).toBe(true)
    expect(storageCalls.some((c) => c.status === 403)).toBe(false)
  })
})
