import { createHash, randomUUID } from 'node:crypto'
import type { AddressInfo } from 'node:net'
import type { Server } from 'node:http'
import express from 'express'
import { vi, describe, it, expect, afterEach } from 'vitest'

// Static fake credentials: the real presigner runs, nothing is sent.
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
import { MemoryCatalogStore } from '../services/vault/catalogStore.memory'
import { SqlCatalogStore, CatalogUnavailableError, type CatalogStore } from '../services/vault/catalogStore'
import type { JournalStoreFence } from '../services/vault/migrationState'
import { _setVaultCatalogForTests, accountBackend } from '../services/vault/accountBackend'

const servers: Server[] = []

it('requires authentication and a Markdown-capable catalog', async () => {
  const { call } = await harness()
  expect((await call('POST', '/markdown', null, {})).status).toBe(401)
  expect((await call('POST', '/markdown', 'u1', {})).status).toBe(503)
})
afterEach(async () => {
  await Promise.all(servers.splice(0).map((s) => new Promise((r) => s.close(r))))
})

interface Harness {
  store: MemoryCatalogStore
  /** Fence writes and catalog migration calls, in the order they happened. */
  events: string[]
  fenceValues: Map<string, string>
  failFence: { on: boolean }
  call: (method: string, path: string, uid: string | null, body?: unknown, headers?: Record<string, string>) => Promise<{ status: number; body: any }>
}

async function harness(opts: { s3Client?: import("@aws-sdk/client-s3").S3Client; store?: CatalogStore | null; allow?: string[] } = {}): Promise<Harness> {
  const memory = new MemoryCatalogStore()
  const events: string[] = []
  const fenceValues = new Map<string, string>()
  const failFence = { on: false }
  // Records the catalog migration calls beside the fence writes.
  const logged = new Proxy(memory, {
    get(target, prop, receiver) {
      const value = Reflect.get(target, prop, receiver)
      if (typeof value !== 'function') return value
      return async (...args: unknown[]) => {
        const result = await value.apply(target, args)
        if (['fenceMigration', 'switchMigration', 'rollbackMigration'].includes(String(prop))) {
          events.push(`catalog:${String(prop)}`)
        }
        return result
      }
    },
  }) as CatalogStore
  const fence: JournalStoreFence = {
    async setJournalStore(uid, value) {
      if (failFence.on) throw new Error('firestore down')
      events.push(`firestore:${value}`)
      fenceValues.set(uid, value)
    },
  }
  const store = opts.store === undefined ? logged : opts.store
  const app = express()
  app.use(express.json())
  app.use('/v1/vault', createVaultRouter({
    getStore: () => store,
    s3Client: opts.s3Client,
    fence,
    migrationAllowList: new Set(opts.allow ?? ['u1', 'u2']),
  }))
  const server = app.listen(0, '127.0.0.1')
  servers.push(server)
  await new Promise((r) => server.once('listening', r))
  const base = `http://127.0.0.1:${(server.address() as AddressInfo).port}/v1/vault`
  return {
    store: memory, events, fenceValues, failFence,
    async call(method, path, uid, body, headers = {}) {
      const res = await fetch(base + path, {
        method,
        headers: {
          ...(uid ? { authorization: `Bearer ${uid}` } : {}),
          ...(body === undefined ? {} : { 'content-type': 'application/json' }),
          'x-argo-vault-format': '1',
          'x-argo-device-id': 'device-a',
          ...headers,
        },
        body: body === undefined ? undefined : JSON.stringify(body),
      })
      return { status: res.status, body: await res.json() }
    },
  }
}

/** start, fence, counts, switch through the store: backend vault, generation 1. */
async function switched(h: Harness, uid: string): Promise<string> {
  const runId = randomUUID()
  await h.store.startMigration(uid, runId)
  await h.store.fenceMigration(uid, runId)
  await h.store.recordMigrationCounts(uid, runId, { source: { entry: 0 }, vault: { entry: 0 } })
  await h.store.switchMigration(uid, runId, { storageKind: 'argo_s3' })
  return runId
}

function item(itemId: string, over: Record<string, unknown> = {}) {
  return {
    itemId, itemType: 'entry', entryType: 'text',
    createdAtMs: 1_765_700_000_000, updatedAtMs: 1_765_700_000_000,
    deleted: false, segmentKey: `vault/segments/ab/${itemId}`, refs: [], flags: {},
    ...over,
  }
}

function commit(revision: number, delta: unknown[], over: Record<string, unknown> = {}) {
  return {
    operationId: randomUUID(), storageGeneration: 1,
    expectedPredecessor: revision - 1, revision,
    manifestKey: `vault/manifests/${String(revision).padStart(12, '0')}`,
    manifestSha256: `sha-${revision}`, delta,
    ...over,
  }
}

const SEGMENT = 'vault/segments/ab/0123456789abcdef0123456789abcdef'

it('publishes a sealed batch once, with the pointer last and all keys scoped to the caller', async () => {
  const send = vi.fn(async (_command: any) => ({ ETag: '"etag"' }))
  const h = await harness({ s3Client: { send } as any })
  await switched(h, 'u1')
  const account = (await h.call('GET', '/account', 'u1')).body
  expect(account.supportsSave).toBe(true)
  const operationId = randomUUID()
  const manifestKey = 'vault/manifests/000000000001-' + operationId
  const manifestSha256 = createHash('sha256').update('sealed').digest('hex')
  const pointer = Buffer.from(JSON.stringify({
    format: 'argo-vault', formatVersion: 1, storageGeneration: 1, revision: 1, seal: { alg: 'A256GCM' },
    vaultId: account.vaultId, manifestKey, manifestSha256,
  })).toString('base64')
  const objects = [SEGMENT, manifestKey].map(key => ({ key, data: Buffer.from('sealed').toString('base64') }))
  const body = commit(1, ['a', 'b'].map(id => item(id, { segmentKey: SEGMENT })),
    { pointer, objects, operationId, manifestKey, manifestSha256 })
  const save = (extra = {}) => h.call('POST', '/save', 'u1', { ...body, ...extra })
  expect((await save({ objects: [...objects, { key: '../other', data: 'YQ==' }] })).status).toBe(400)
  expect((await save({ objects: [objects[0], { key: manifestKey, data: 'YQ==' }] })).status).toBe(400)
  expect(send).not.toHaveBeenCalled()
  expect((await save()).body).toMatchObject({ committed: true, pointerEtag: '"etag"', revision: 1 })
  expect((await save()).body.replayed).toBe(true)
  expect(send.mock.calls.map(([command]) => command.input.Key)).toEqual(
    [SEGMENT, manifestKey, 'vault/current'].map(key => 'users/u1/' + key))
  expect(send.mock.calls[2][0].input.IfNoneMatch).toBe('*')
  expect(await h.store.getItems('u1', ['a', 'b'])).toHaveLength(2)

  const nextId = randomUUID()
  const nextKey = 'vault/manifests/000000000002-' + nextId
  const nextSegment = SEGMENT.slice(0, -1) + '0'
  const nextPointer = Buffer.from(JSON.stringify({
    ...JSON.parse(Buffer.from(pointer, 'base64').toString()), revision: 2, manifestKey: nextKey,
  })).toString('base64')
  const call = 'live-' + randomUUID()
  const ref = 'vault/objects/ab/' + 'c'.repeat(32)
  const audio = { key: ref, data: Buffer.from('LLM1encrypted').toString('base64') }
  const nextObjects = [nextSegment, nextKey].map(key => ({ key, data: objects[0].data }))
  const next = commit(2, [item(call, { itemType: 'conversation', entryType: undefined, refs: [ref], segmentKey: nextSegment })], {
    operationId: nextId, manifestKey: nextKey, manifestSha256, pointer: nextPointer,
    objects: [audio, ...nextObjects],
  })
  expect((await save(next)).status).toBe(400)
  for (const invalid of [{ ...audio, key: 'voice/other.m4a' }, { ...audio, data: 'YQ==' }]) {
    expect((await save({ ...next, ifMatch: '"etag"', objects: [invalid, ...nextObjects] })).status).toBe(400)
  }
  expect((await save({ ...next, ifMatch: '"etag"' })).body.revision).toBe(2)
  expect(send.mock.calls[6][0].input.IfMatch).toBe('"etag"')
  expect(send.mock.calls[6][0].input.IfNoneMatch).toBeUndefined()
})

describe('authentication', () => {
  it('refuses every route without a token', async () => {
    const h = await harness()
    for (const [method, path] of [
      ['GET', '/account'], ['POST', '/object-urls'], ['POST', '/revisions'], ['POST', '/save'], ['GET', '/changes'],
      ['GET', '/timeline'], ['GET', '/items?ids=a'], ['POST', '/migration'],
    ]) {
      const res = await h.call(method, path, null, method === 'POST' ? {} : undefined)
      expect([method, path, res.status]).toEqual([method, path, 401])
    }
  })
})

describe('no database configured', () => {
  it('fails closed on /account and every other route', async () => {
    const h = await harness({ store: null })
    const account = await h.call('GET', '/account', 'u1')
    expect(account.status).toBe(503)
    expect(account.body).toEqual({ error: 'vault_unavailable' })

    for (const [method, path, body] of [
      ['POST', '/object-urls', { objects: [{ key: 'vault/current', op: 'get' }] }],
      ['POST', '/revisions', commit(1, [])],
      ['GET', '/changes', undefined],
      ['GET', '/timeline', undefined],
      ['GET', '/items?ids=a', undefined],
      ['POST', '/migration', { action: 'start', runId: randomUUID() }],
    ] as const) {
      const res = await h.call(method, path, 'u1', body)
      expect([path, res.status, res.body]).toEqual([path, 503, { error: 'vault_unavailable' }])
    }
  })

  it('answers 503 when the database cannot be reached', async () => {
    const down = new Proxy(new MemoryCatalogStore(), {
      get: (target, prop) => typeof (target as any)[prop] === 'function'
        ? async () => { throw new CatalogUnavailableError() }
        : (target as any)[prop],
    })
    const h = await harness({ store: down })
    // A vault account must not be told it is on Firestore because of an outage.
    expect(await h.call('GET', '/account', 'u1')).toEqual({ status: 503, body: { error: 'vault_unavailable' } })
    expect(await h.call('GET', '/changes', 'u1')).toEqual({ status: 503, body: { error: 'vault_unavailable' } })
  })
})

describe('GET /account', () => {
  it('answers firestore for a user with no row', async () => {
    const h = await harness()
    expect((await h.call('GET', '/account', 'u1')).body).toEqual({
      backend: 'firestore', migrationState: 'none', migrationAllowed: true,
    })
  })

  it('says whether an account on Firestore may migrate', async () => {
    const h = await harness({ allow: ['u1'] })
    expect((await h.call('GET', '/account', 'u1')).body.migrationAllowed).toBe(true)
    expect((await h.call('GET', '/account', 'u2')).body).toEqual({
      backend: 'firestore', migrationState: 'none', migrationAllowed: false,
    })
    // A run that is under way keeps the answer: the account is still on Firestore.
    await h.call('POST', '/migration', 'u1', { action: 'start', runId: randomUUID() })
    expect((await h.call('GET', '/account', 'u1')).body).toMatchObject({
      backend: 'firestore', migrationState: 'copying', migrationAllowed: true,
    })
    // Once switched there is nothing left to migrate.
    await switched(h, 'u1')
    expect((await h.call('GET', '/account', 'u1')).body).toMatchObject({ backend: 'vault', migrationAllowed: false })
  })

  it('returns the account state and the storage root', async () => {
    const h = await harness()
    await switched(h, 'u1')
    const { status, body } = await h.call('GET', '/account', 'u1')
    expect(status).toBe(200)
    expect(body).toEqual({
      backend: 'vault', migrationState: 'switched', storageGeneration: 1, storageKind: 'argo_s3',
      vaultId: expect.stringMatching(/^[0-9a-f-]{36}$/), headRevision: 0, headManifestSha256: null,
      writesPaused: false, minFormatVersion: 1, root: 'users/u1/', migrationAllowed: false, supportsSave: true, supportsCallSave: true,
    })
  })
})

describe('POST /revisions', () => {
  it('commits a revision', async () => {
    const h = await harness()
    await switched(h, 'u1')
    const res = await h.call('POST', '/revisions', 'u1', commit(1, [item('e1')]))
    expect(res).toEqual({ status: 200, body: { committed: true, revision: 1, cursor: 1, replayed: false } })
    expect((await h.call('GET', '/account', 'u1')).body).toMatchObject({ headRevision: 1, headManifestSha256: 'sha-1' })
  })

  it('replays the stored answer for the same operationId', async () => {
    const h = await harness()
    await switched(h, 'u1')
    const body = commit(1, [item('e1')])
    await h.call('POST', '/revisions', 'u1', body)
    const again = await h.call('POST', '/revisions', 'u1', body)
    expect(again).toEqual({ status: 200, body: { committed: true, revision: 1, cursor: 1, replayed: true } })
    expect((await h.call('GET', '/changes', 'u1')).body.items).toHaveLength(1)
  })

  it('answers 409 predecessor_mismatch with the head', async () => {
    const h = await harness()
    await switched(h, 'u1')
    await h.call('POST', '/revisions', 'u1', commit(1, [item('e1')]))
    const res = await h.call('POST', '/revisions', 'u1', commit(1, [item('e2')]))
    expect(res).toEqual({ status: 409, body: { error: 'predecessor_mismatch', headRevision: 1 } })
  })

  it('answers 409 stale_generation with the current generation', async () => {
    const h = await harness()
    await switched(h, 'u1')
    await h.store.advanceStorageGeneration('u1', { expectedGeneration: 1, storageKind: 'user_s3' })
    const res = await h.call('POST', '/revisions', 'u1', commit(1, [item('e1')]))
    expect(res).toEqual({ status: 409, body: { error: 'stale_generation', storageGeneration: 2 } })
  })

  it('answers 423 while writes are paused', async () => {
    const h = await harness()
    await switched(h, 'u1')
    await h.store.setWritesPaused('u1', true)
    const body = commit(1, [item('e1')])
    expect(await h.call('POST', '/revisions', 'u1', body)).toEqual({ status: 423, body: { error: 'writes_paused' } })
    await h.store.setWritesPaused('u1', false)
    expect((await h.call('POST', '/revisions', 'u1', body)).status).toBe(200)
  })

  it('answers 426 for an old or missing format version', async () => {
    const h = await harness()
    await switched(h, 'u1')
    const old = await h.call('POST', '/revisions', 'u1', commit(1, [item('e1')]), { 'x-argo-vault-format': '0' })
    expect(old).toEqual({ status: 426, body: { error: 'client_update_required', minFormatVersion: 1 } })
    const missing = await h.call('POST', '/revisions', 'u1', commit(1, [item('e1')]), { 'x-argo-vault-format': '' })
    expect(missing.status).toBe(426)
    const junk = await h.call('POST', '/revisions', 'u1', commit(1, [item('e1')]), { 'x-argo-vault-format': 'v1' })
    expect(junk.status).toBe(400)
    expect(junk.body.error).toBe('invalid_request')
  })

  it('answers 400 for a malformed request and 404 for a user with no account', async () => {
    const h = await harness()
    await switched(h, 'u1')
    const bad = await h.call('POST', '/revisions', 'u1', commit(1, [item('e1')], { operationId: 'nope' }))
    expect(bad.status).toBe(400)
    expect(bad.body).toMatchObject({ error: 'invalid_request', message: expect.any(String) })
    const noDevice = await h.call('POST', '/revisions', 'u1', commit(1, []), { 'x-argo-device-id': '' })
    expect(noDevice.status).toBe(400)
    const none = await h.call('POST', '/revisions', 'stranger', commit(1, []))
    expect(none).toEqual({ status: 404, body: { error: 'account_not_found' } })
  })

  it('lets the fenced migration run commit through the fence and drops its counts', async () => {
    const h = await harness()
    const runId = randomUUID()
    const counts = { source: { entry: 1 }, vault: { entry: 1 } }
    await h.call('POST', '/migration', 'u1', { action: 'start', runId })
    await h.call('POST', '/revisions', 'u1', commit(1, [item('copied')], { storageGeneration: 0 }))
    await h.call('POST', '/migration', 'u1', { action: 'fence', runId })
    await h.call('POST', '/migration', 'u1', { action: 'counts', runId, counts })

    const late = commit(2, [item('late')], { storageGeneration: 0 })
    expect(await h.call('POST', '/revisions', 'u1', late)).toEqual({ status: 423, body: { error: 'writes_paused' } })
    expect(await h.call('POST', '/revisions', 'u1', { ...late, migrationRunId: randomUUID() }))
      .toEqual({ status: 423, body: { error: 'writes_paused' } })
    expect((await h.call('POST', '/revisions', 'u1', { ...late, migrationRunId: 'nope' })).status).toBe(400)
    expect(await h.call('POST', '/revisions', 'u1', { ...late, migrationRunId: runId }))
      .toEqual({ status: 200, body: { committed: true, revision: 2, cursor: 2, replayed: false } })

    // Counts from before that commit are gone, so the switch waits for new ones.
    expect(await h.call('POST', '/migration', 'u1', { action: 'switch', runId }))
      .toEqual({ status: 409, body: { error: 'migration_counts', reason: 'missing' } })
    await h.call('POST', '/migration', 'u1', { action: 'counts', runId, counts: { source: { entry: 2 }, vault: { entry: 2 } } })
    expect((await h.call('POST', '/migration', 'u1', { action: 'switch', runId })).body)
      .toMatchObject({ backend: 'vault', headRevision: 2, storageGeneration: 1 })
  })

  it('takes the owner from the token, never from the body', async () => {
    const h = await harness()
    await switched(h, 'u1')
    await switched(h, 'u2')
    const res = await h.call('POST', '/revisions', 'u2', { ...commit(1, [item('mine')]), uid: 'u1' })
    expect(res.status).toBe(200)
    expect((await h.call('GET', '/changes', 'u1')).body.items).toEqual([])
    expect((await h.call('GET', '/changes', 'u2')).body.items).toHaveLength(1)
  })
})

describe('cross-account denial', () => {
  it('keeps one user out of the changes, timeline, items and runs of another', async () => {
    const h = await harness({ allow: ['u1', 'u2'] })
    const runId = await switched(h, 'u1')
    await h.call('POST', '/revisions', 'u1', commit(1, [item('secret')]))

    expect((await h.call('GET', '/changes', 'u2')).body).toEqual({ items: [], cursor: 0, headRevision: 0, hasMore: false })
    expect((await h.call('GET', '/timeline', 'u2')).body).toEqual({ refs: [], next: null, headRevision: 0 })
    expect((await h.call('GET', '/items?ids=secret', 'u2')).body).toEqual({ refs: [] })
    expect((await h.call('GET', '/account', 'u2')).body).toEqual({ backend: 'firestore', migrationState: 'none', migrationAllowed: true })
    // Another user's run ID is unknown to this user.
    const rollback = await h.call('POST', '/migration', 'u2', { action: 'rollback', runId })
    expect(rollback).toEqual({ status: 404, body: { error: 'migration_run_not_found' } })
    expect((await h.call('GET', '/account', 'u1')).body.backend).toBe('vault')
  })
})

describe('GET /changes', () => {
  it('orders by revision then item ID and includes tombstones', async () => {
    const h = await harness()
    await switched(h, 'u1')
    await h.call('POST', '/revisions', 'u1', commit(1, [item('b'), item('a')]))
    await h.call('POST', '/revisions', 'u1', commit(2, [item('c', { deleted: true, refs: ['journals/c/audio.m4a'] })]))
    const { body } = await h.call('GET', '/changes', 'u1')
    expect(body.items.map((i: any) => [i.revision, i.itemId, i.deleted])).toEqual([[1, 'a', false], [1, 'b', false], [2, 'c', true]])
    expect(body.items[2]).toEqual({
      itemId: 'c', itemType: 'entry', parentId: null, entryType: 'text', revision: 2, deleted: true,
      createdAtMs: 1_765_700_000_000, updatedAtMs: 1_765_700_000_000,
      segmentKey: 'vault/segments/ab/c', refs: ['journals/c/audio.m4a'], flags: {},
    })
    expect(body).toMatchObject({ cursor: 2, headRevision: 2, hasMore: false })
  })

  it('pages without splitting a revision', async () => {
    const h = await harness()
    await switched(h, 'u1')
    await h.call('POST', '/revisions', 'u1', commit(1, [item('a1'), item('a2')]))
    await h.call('POST', '/revisions', 'u1', commit(2, [item('b1'), item('b2')]))
    await h.call('POST', '/revisions', 'u1', commit(3, [item('c1')]))

    const first = (await h.call('GET', '/changes?limit=3', 'u1')).body
    expect(first.items.map((i: any) => i.itemId)).toEqual(['a1', 'a2'])
    expect(first).toMatchObject({ cursor: 1, headRevision: 3, hasMore: true })

    const second = (await h.call('GET', `/changes?after=${first.cursor}&limit=3`, 'u1')).body
    expect(second.items.map((i: any) => i.itemId)).toEqual(['b1', 'b2', 'c1'])
    expect(second).toMatchObject({ cursor: 3, headRevision: 3, hasMore: false })

    // A single revision larger than the limit is delivered whole.
    const whole = (await h.call('GET', '/changes?limit=1', 'u1')).body
    expect(whole.items.map((i: any) => i.itemId)).toEqual(['a1', 'a2'])
    expect(whole).toMatchObject({ cursor: 1, hasMore: true })

    const done = (await h.call('GET', '/changes?after=3', 'u1')).body
    expect(done).toEqual({ items: [], cursor: 3, headRevision: 3, hasMore: false })
  })

  it('rejects a bad cursor or limit', async () => {
    const h = await harness()
    for (const q of ['after=-1', 'after=abc', 'limit=0', 'limit=1.5']) {
      const res = await h.call('GET', `/changes?${q}`, 'u1')
      expect([q, res.status, res.body.error]).toEqual([q, 400, 'invalid_request'])
    }
  })
})

describe('GET /timeline', () => {
  it('orders newest first, breaks equal timestamps by item ID, and pages on the boundary', async () => {
    const h = await harness()
    await switched(h, 'u1')
    // 45 live entries: 25 share one timestamp, so a page boundary falls inside the tie.
    const same = Array.from({ length: 25 }, (_, i) => item(`same-${String(i).padStart(2, '0')}`, { createdAtMs: 2_000 }))
    const older = Array.from({ length: 20 }, (_, i) => item(`old-${String(i).padStart(2, '0')}`, { createdAtMs: 1_000 + i }))
    const others = [
      item('gone', { createdAtMs: 9_000, deleted: true }),
      item('chat-1', { itemType: 'conversation', entryType: null, createdAtMs: 9_000 }),
    ]
    await h.call('POST', '/revisions', 'u1', commit(1, [...older, ...same, ...others]))

    const expected = [
      ...same.map((i) => i.itemId).sort().reverse(),
      ...older.map((i) => i.itemId).sort().reverse(),
    ]
    const seen: string[] = []
    let before = ''
    const sizes: number[] = []
    for (let page = 0; page < 5; page++) {
      const { status, body } = await h.call('GET', `/timeline?type=entry${before}`, 'u1')
      expect(status).toBe(200)
      sizes.push(body.refs.length)
      seen.push(...body.refs.map((r: any) => r.itemId))
      expect(body.headRevision).toBe(1)
      if (body.next === null) break
      const last = body.refs[body.refs.length - 1]
      expect(body.next).toBe(`${last.createdAtMs}.${last.itemId}`)
      before = `&before=${encodeURIComponent(body.next)}`
    }
    expect(sizes).toEqual([20, 20, 5])
    expect(seen).toEqual(expected)
  })

  it('ends an exact multiple of the page size without an empty page cursor', async () => {
    const h = await harness()
    await switched(h, 'u1')
    await h.call('POST', '/revisions', 'u1', commit(1, Array.from({ length: 20 }, (_, i) => item(`e${i}`, { createdAtMs: 1_000 + i }))))
    const { body } = await h.call('GET', '/timeline', 'u1')
    expect(body.refs).toHaveLength(20)
    expect(body.next).toBeNull()
  })

  it('returns the ref shape, honours a smaller limit and caps a larger one', async () => {
    const h = await harness()
    await switched(h, 'u1')
    const delta = Array.from({ length: 25 }, (_, i) => item(`e${String(i).padStart(2, '0')}`, { createdAtMs: 1_000 + i }))
    delta[24] = item('e24', {
      entryType: 'video', createdAtMs: 1_024, refs: ['journals/e24/video.mp4', 'journals/e24/thumb.jpg'],
      flags: { thumbnailRef: 'journals/e24/thumb.jpg' },
    })
    await h.call('POST', '/revisions', 'u1', commit(1, delta))

    const small = (await h.call('GET', '/timeline?limit=2', 'u1')).body
    expect(small.refs).toHaveLength(2)
    expect(small.refs[0]).toEqual({
      itemId: 'e24', itemType: 'entry', parentId: null, entryType: 'video', createdAtMs: 1_024, updatedAtMs: 1_765_700_000_000,
      revision: 1, segmentKey: 'vault/segments/ab/e24',
      refs: ['journals/e24/video.mp4', 'journals/e24/thumb.jpg'], thumbnailRef: 'journals/e24/thumb.jpg',
    })
    expect(small.refs[1].thumbnailRef).toBeNull()
    expect(small.next).toBe('1023.e23')
    expect((await h.call('GET', '/timeline?limit=500', 'u1')).body.refs).toHaveLength(20)
  })

  it('lists conversations separately and rejects a bad type or cursor', async () => {
    const h = await harness()
    await switched(h, 'u1')
    await h.call('POST', '/revisions', 'u1', commit(1, [
      item('e1'), item('chat.with.dots', { itemType: 'conversation', entryType: null, createdAtMs: 5, updatedAtMs: 6 }),
      item('chat-0', { itemType: 'conversation', entryType: null, createdAtMs: 4, updatedAtMs: 9 }),
    ]))
    const chats = (await h.call('GET', '/timeline?type=conversation&limit=1', 'u1')).body
    expect(chats.refs.map((r: any) => r.itemId)).toEqual(['chat.with.dots'])
    expect(chats.next).toBe('5.chat.with.dots')
    const active = (await h.call('GET', '/timeline?type=conversation&order=activity&limit=1', 'u1')).body
    expect(active.next).toBe('9.chat-0')
    const rest = (await h.call('GET', `/timeline?type=conversation&before=${chats.next}`, 'u1')).body
    expect(rest.refs.map((r: any) => r.itemId)).toEqual(['chat-0'])

    for (const q of ['type=messages', 'before=abc', 'before=12', 'before=.x', 'limit=0']) {
      const res = await h.call('GET', `/timeline?${q}`, 'u1')
      expect([q, res.status, res.body.error]).toEqual([q, 400, 'invalid_request'])
    }
  })
})

describe('GET /items', () => {
  it('returns live refs by ID', async () => {
    const h = await harness()
    await switched(h, 'u1')
    await h.call('POST', '/revisions', 'u1', commit(1, [item('a'), item('b'), item('c', { deleted: true })]))
    const { body } = await h.call('GET', '/items?ids=a,c,missing,b', 'u1')
    expect(body.refs.map((r: any) => r.itemId).sort()).toEqual(['a', 'b'])
    expect(body.refs[0]).toHaveProperty('segmentKey')
  })

  it('rejects a missing list and more than 100 IDs', async () => {
    const h = await harness()
    expect((await h.call('GET', '/items', 'u1')).status).toBe(400)
    const many = Array.from({ length: 101 }, (_, i) => `i${i}`).join(',')
    expect((await h.call('GET', `/items?ids=${many}`, 'u1')).status).toBe(400)
  })
})

describe('POST /object-urls', () => {
  const put = { key: SEGMENT, op: 'put', contentType: 'application/octet-stream', ifNoneMatch: '*' }
  const del = { key: 'journals/j1/audio.m4a', op: 'delete' }
  const reads = [{ key: 'vault/current', op: 'get' }, { key: SEGMENT, op: 'head' }]

  it('signs reads and writes for the caller on the current generation', async () => {
    const h = await harness()
    await switched(h, 'u1')
    const { status, body } = await h.call('POST', '/object-urls', 'u1', { storageGeneration: 1, objects: [put, ...reads] })
    expect(status).toBe(200)
    expect(body.objects).toHaveLength(3)
    expect(new URL(body.objects[0].url).pathname).toBe(`/users/u1/${SEGMENT}`)
    expect(body.objects[0].headers).toEqual({ 'If-None-Match': '*', 'Content-Type': 'application/octet-stream' })
  })

  it('refuses a put or delete on a stale generation', async () => {
    const h = await harness()
    await switched(h, 'u1')
    await h.store.advanceStorageGeneration('u1', { expectedGeneration: 1, storageKind: 'user_s3' })
    for (const object of [put, del]) {
      const res = await h.call('POST', '/object-urls', 'u1', { storageGeneration: 1, objects: [object] })
      expect(res).toEqual({ status: 409, body: { error: 'stale_generation', storageGeneration: 2 } })
    }
    // A write with no generation on a switched account is stale as well.
    expect((await h.call('POST', '/object-urls', 'u1', { objects: [put] })).status).toBe(409)
    expect((await h.call('POST', '/object-urls', 'u1', { storageGeneration: 2, objects: [put] })).status).toBe(200)
  })

  it('refuses writes while paused or fenced and still signs reads', async () => {
    const h = await harness()
    await switched(h, 'u1')
    await h.store.setWritesPaused('u1', true)
    for (const object of [put, del]) {
      const res = await h.call('POST', '/object-urls', 'u1', { storageGeneration: 1, objects: [object, ...reads] })
      expect(res).toEqual({ status: 423, body: { error: 'writes_paused' } })
    }
    expect((await h.call('POST', '/object-urls', 'u1', { storageGeneration: 1, objects: reads })).status).toBe(200)

    const runId = randomUUID()
    await h.store.startMigration('u2', runId)
    // The migrator copies on generation 0, sent as no storageGeneration.
    expect((await h.call('POST', '/object-urls', 'u2', { objects: [put] })).status).toBe(200)
    await h.store.fenceMigration('u2', runId)
    expect((await h.call('POST', '/object-urls', 'u2', { objects: [put] })).status).toBe(423)
    expect((await h.call('POST', '/object-urls', 'u2', { objects: reads })).status).toBe(200)
    // Only the fenced run writes through the fence.
    expect(await h.call('POST', '/object-urls', 'u2', { objects: [put], migrationRunId: randomUUID() }))
      .toEqual({ status: 423, body: { error: 'writes_paused' } })
    expect((await h.call('POST', '/object-urls', 'u2', { objects: [put, del], migrationRunId: runId })).status).toBe(200)
    expect((await h.call('POST', '/object-urls', 'u2', { objects: [put], migrationRunId: 'nope' })).status).toBe(400)
  })

  it('gives a Firestore account write URLs only while it is allow-listed and has an active run', async () => {
    const h = await harness({ allow: ['u1'] })
    const runId = randomUUID()
    // No account row.
    expect(await h.call('POST', '/object-urls', 'u1', { objects: [put] }))
      .toEqual({ status: 404, body: { error: 'account_not_found' } })
    await h.store.startMigration('u1', runId)
    expect((await h.call('POST', '/object-urls', 'u1', { objects: [put] })).status).toBe(200)
    // The run ended: failed, then (a new run) rolled back.
    await h.store.failMigration('u1', runId, 'stopped')
    expect(await h.call('POST', '/object-urls', 'u1', { objects: [put] }))
      .toEqual({ status: 409, body: { error: 'migration_state', state: 'failed' } })
    const second = randomUUID()
    await h.store.startMigration('u1', second)
    await h.store.rollbackMigration('u1', second)
    for (const object of [put, del]) {
      expect(await h.call('POST', '/object-urls', 'u1', { objects: [object] }))
        .toEqual({ status: 409, body: { error: 'migration_state', state: 'rolled_back' } })
    }
    expect((await h.call('POST', '/object-urls', 'u1', { objects: reads })).status).toBe(200)

    // A run that exists for a uid no longer on the list gives no write URL either.
    await h.store.startMigration('u3', randomUUID())
    for (const object of [put, del]) {
      expect(await h.call('POST', '/object-urls', 'u3', { objects: [object] }))
        .toEqual({ status: 403, body: { error: 'migration_not_allowed' } })
    }
    expect((await h.call('POST', '/object-urls', 'u3', { objects: reads })).status).toBe(200)
    // A switched account writes whether or not it is still on the list.
    await switched(h, 'u4')
    expect((await h.call('POST', '/object-urls', 'u4', { storageGeneration: 1, objects: [put] })).status).toBe(200)
  })

  it('answers 503 when the catalog cannot be reached during the write check', async () => {
    const h = await harness()
    await switched(h, 'u1')
    h.store.assertWritable = async () => { throw new CatalogUnavailableError() }
    expect(await h.call('POST', '/object-urls', 'u1', { storageGeneration: 1, objects: [put] }))
      .toEqual({ status: 503, body: { error: 'vault_unavailable' } })
  })

  it('refuses writes from an old format and for a user with no account, and lets reads pass', async () => {
    const h = await harness()
    await switched(h, 'u1')
    const old = await h.call('POST', '/object-urls', 'u1', { storageGeneration: 1, objects: [put] }, { 'x-argo-vault-format': '0' })
    expect(old).toEqual({ status: 426, body: { error: 'client_update_required', minFormatVersion: 1 } })
    expect(await h.call('POST', '/object-urls', 'nobody', { objects: [put] }))
      .toEqual({ status: 404, body: { error: 'account_not_found' } })
    expect((await h.call('POST', '/object-urls', 'nobody', { objects: reads })).status).toBe(200)
  })

  it('still applies the key rules of the object URL service', async () => {
    const h = await harness()
    await switched(h, 'u1')
    const res = await h.call('POST', '/object-urls', 'u1', { storageGeneration: 1, objects: [{ key: '../u2/vault/current', op: 'get' }] })
    expect(res.status).toBe(400)
  })
})

describe('POST /migration', () => {
  const counts = { source: { entry: 3, conversation: 1 }, vault: { conversation: 1, entry: 3 } }

  it('runs start, checkpoint, counts, fence, switch for an allow-listed user', async () => {
    const h = await harness({ allow: ['u1'] })
    const runId = randomUUID()

    const start = await h.call('POST', '/migration', 'u1', { action: 'start', runId })
    expect(start.status).toBe(200)
    expect(start.body).toEqual({
      backend: 'firestore', migrationState: 'copying', storageGeneration: 0, storageKind: null,
      vaultId: expect.any(String), headRevision: 0, headManifestSha256: null,
      writesPaused: false, minFormatVersion: 1, root: 'users/u1/', runId, runState: 'copying',
    })
    // The migrator commits its copy on generation 0.
    expect((await h.call('POST', '/revisions', 'u1', commit(1, [item('copied')], { storageGeneration: 0 }))).status).toBe(200)

    const checkpoint = await h.call('POST', '/migration', 'u1', { action: 'checkpoint', runId, checkpoint: { journals: 120, lastId: 'j-120' } })
    expect(checkpoint.body).toMatchObject({ runState: 'copying' })
    expect((await h.store.getMigrationRun('u1', runId))!.checkpoint).toEqual({ journals: 120, lastId: 'j-120' })

    expect((await h.call('POST', '/migration', 'u1', { action: 'verify', runId, counts })).body)
      .toMatchObject({ migrationState: 'verifying', runState: 'verifying' })

    const fence = await h.call('POST', '/migration', 'u1', { action: 'fence', runId })
    expect(fence.body).toMatchObject({ backend: 'firestore', migrationState: 'fenced', writesPaused: true, runState: 'fenced' })
    expect(h.fenceValues.get('u1')).toBe('vault')

    // Counts taken before the fence do not count.
    expect(await h.call('POST', '/migration', 'u1', { action: 'switch', runId }))
      .toEqual({ status: 409, body: { error: 'migration_counts', reason: 'missing' } })
    await h.call('POST', '/migration', 'u1', { action: 'counts', runId, counts: { source: { entry: 3 }, vault: { entry: 2 } } })
    expect(await h.call('POST', '/migration', 'u1', { action: 'switch', runId }))
      .toEqual({ status: 409, body: { error: 'migration_counts', reason: 'mismatch' } })
    await h.call('POST', '/migration', 'u1', { action: 'counts', runId, counts })

    const done = await h.call('POST', '/migration', 'u1', { action: 'switch', runId })
    expect(done.status).toBe(200)
    expect(done.body).toMatchObject({
      backend: 'vault', migrationState: 'switched', storageGeneration: 1, storageKind: 'argo_s3',
      writesPaused: false, headRevision: 1, runId, runState: 'switched',
    })
    expect(h.fenceValues.get('u1')).toBe('vault')
  })

  it('a switch and a rollback are visible to the next backend check at once, not after the cache expires', async () => {
    const h = await harness({ allow: ['u1'] })
    // The permission checks of the hosted routes read the same catalog through a 30 second cache.
    _setVaultCatalogForTests(() => h.store)
    try {
      const runId = randomUUID()
      await h.call('POST', '/migration', 'u1', { action: 'start', runId })
      const at = 1_000_000
      expect(await accountBackend('u1', at)).toBe('firestore')
      await h.call('POST', '/revisions', 'u1', commit(1, [item('copied')], { storageGeneration: 0 }))
      await h.call('POST', '/migration', 'u1', { action: 'fence', runId })
      // Asked again while fenced, so the answer cached before the switch is 'firestore'.
      expect(await accountBackend('u1', at)).toBe('firestore')
      await h.call('POST', '/migration', 'u1', { action: 'counts', runId, counts })
      expect((await h.call('POST', '/migration', 'u1', { action: 'switch', runId })).body).toMatchObject({ backend: 'vault' })
      // The same instant: the cached answer would still be valid for 30 seconds.
      expect(await accountBackend('u1', at)).toBe('vault')

      expect((await h.call('POST', '/migration', 'u1', { action: 'rollback', runId })).body).toMatchObject({ backend: 'firestore' })
      expect(await accountBackend('u1', at)).toBe('firestore')

      // An action that does not move the account leaves the cached answer alone.
      const reads = vi.spyOn(h.store, 'getAccount')
      const next = randomUUID()
      await h.call('POST', '/migration', 'u1', { action: 'start', runId: next })
      reads.mockClear()
      expect(await accountBackend('u1', at)).toBe('firestore')
      expect(reads).not.toHaveBeenCalled()
      // A failed run drops it too.
      await h.call('POST', '/migration', 'u1', { action: 'fail', runId: next, reason: 'test' })
      expect(await accountBackend('u1', at)).toBe('firestore')
      expect(reads).toHaveBeenCalled()
    } finally {
      _setVaultCatalogForTests()
    }
  })

  it('refuses every action for a user who is not on the allow list', async () => {
    const h = await harness({ allow: ['someone-else'] })
    const runId = randomUUID()
    // Even with a run in the catalog, no action moves it.
    await h.store.startMigration('u1', runId)
    for (const action of ['start', 'checkpoint', 'counts', 'verify', 'fence', 'switch', 'rollback', 'fail']) {
      expect([action, await h.call('POST', '/migration', 'u1', { action, runId: action === 'start' ? randomUUID() : runId, checkpoint: {}, counts })])
        .toEqual([action, { status: 403, body: { error: 'migration_not_allowed' } }])
    }
    expect(h.events).toEqual([])
    expect(h.fenceValues.size).toBe(0)
    expect(await h.store.getAccount('u1')).toMatchObject({ migrationState: 'copying', writesPaused: false })
    expect((await h.store.getMigrationRun('u1', runId))!.state).toBe('copying')
  })

  it('allows nobody when the allow list is empty, so no account row is ever created', async () => {
    const h = await harness({ allow: [] })
    expect(await h.call('POST', '/migration', 'u1', { action: 'start', runId: randomUUID() }))
      .toEqual({ status: 403, body: { error: 'migration_not_allowed' } })
    expect(await h.store.getAccount('u1')).toBeNull()
    const put = { key: SEGMENT, op: 'put', contentType: 'application/octet-stream', ifNoneMatch: '*' }
    expect((await h.call('POST', '/object-urls', 'u1', { objects: [put] })).status).toBe(404)
  })

  it('writes the Firestore fence before the catalog on fence and switch', async () => {
    const h = await harness({ allow: ['u1'] })
    const runId = randomUUID()
    await h.call('POST', '/migration', 'u1', { action: 'start', runId })
    await h.call('POST', '/migration', 'u1', { action: 'fence', runId })
    // The field is written before the catalog and confirmed after it.
    expect(h.events).toEqual(['firestore:vault', 'catalog:fenceMigration', 'firestore:vault'])
    await h.call('POST', '/migration', 'u1', { action: 'counts', runId, counts })
    await h.call('POST', '/migration', 'u1', { action: 'switch', runId })
    expect(h.events.slice(3)).toEqual(['firestore:vault', 'catalog:switchMigration', 'firestore:vault'])
  })

  it('leaves the catalog untouched when the Firestore fence cannot be written', async () => {
    const h = await harness({ allow: ['u1'] })
    const runId = randomUUID()
    await h.call('POST', '/migration', 'u1', { action: 'start', runId })
    h.failFence.on = true
    expect(await h.call('POST', '/migration', 'u1', { action: 'fence', runId }))
      .toEqual({ status: 503, body: { error: 'fence_unavailable' } })
    expect(h.events).toEqual([])
    expect(await h.store.getAccount('u1')).toMatchObject({ migrationState: 'copying', writesPaused: false })
  })

  it('stays fenced when the catalog write fails after the Firestore fence, and a retry completes', async () => {
    const h = await harness({ allow: ['u1'] })
    const runId = randomUUID()
    await h.call('POST', '/migration', 'u1', { action: 'start', runId })
    const original = h.store.fenceMigration.bind(h.store)
    h.store.fenceMigration = async () => { throw new CatalogUnavailableError() }
    expect((await h.call('POST', '/migration', 'u1', { action: 'fence', runId })).status).toBe(503)
    // The crash window: Firestore is closed, the catalog has not moved.
    expect(h.fenceValues.get('u1')).toBe('vault')
    expect(await h.store.getAccount('u1')).toMatchObject({ migrationState: 'copying' })

    h.store.fenceMigration = original
    expect((await h.call('POST', '/migration', 'u1', { action: 'fence', runId })).body).toMatchObject({ runState: 'fenced' })
    expect(h.fenceValues.get('u1')).toBe('vault')
  })

  it('does not fence Firestore for a fence or switch the catalog would refuse', async () => {
    const h = await harness({ allow: ['u1'] })
    const runId = randomUUID()
    expect(await h.call('POST', '/migration', 'u1', { action: 'fence', runId }))
      .toEqual({ status: 404, body: { error: 'migration_run_not_found' } })
    await h.call('POST', '/migration', 'u1', { action: 'start', runId })
    expect(await h.call('POST', '/migration', 'u1', { action: 'switch', runId }))
      .toEqual({ status: 409, body: { error: 'migration_state', state: 'copying' } })
    await h.call('POST', '/migration', 'u1', { action: 'fail', runId, error: 'copy stopped at journal 12' })
    expect(await h.call('POST', '/migration', 'u1', { action: 'fence', runId }))
      .toEqual({ status: 409, body: { error: 'migration_state', state: 'failed' } })
    // The only Firestore write is the reopen that `fail` always makes.
    expect(h.events).toEqual(['firestore:firestore'])
    expect(h.fenceValues.get('u1')).toBe('firestore')
  })

  it('rolls back before any vault write: catalog first, then Firestore reopens', async () => {
    const h = await harness({ allow: ['u1'] })
    const runId = randomUUID()
    await h.call('POST', '/migration', 'u1', { action: 'start', runId })
    await h.call('POST', '/migration', 'u1', { action: 'fence', runId })
    await h.call('POST', '/migration', 'u1', { action: 'counts', runId, counts })
    await h.call('POST', '/migration', 'u1', { action: 'switch', runId })
    h.events.length = 0

    const rolled = await h.call('POST', '/migration', 'u1', { action: 'rollback', runId })
    expect(rolled.status).toBe(200)
    expect(rolled.body).toMatchObject({
      backend: 'firestore', migrationState: 'rolled_back', writesPaused: false, storageGeneration: 2, runState: 'rolled_back',
    })
    expect(h.events).toEqual(['catalog:rollbackMigration', 'firestore:firestore'])
    // Repeating the rollback is safe.
    expect((await h.call('POST', '/migration', 'u1', { action: 'rollback', runId })).status).toBe(200)
    expect(h.fenceValues.get('u1')).toBe('firestore')
    expect(h.fenceValues.get('u1')).toBe('firestore')
    // A client that saw the switch cannot keep committing.
    expect((await h.call('POST', '/revisions', 'u1', commit(1, [item('late')]))).status).toBe(409)
  })

  it('clears a fence left by a run that failed while the fence was being written', async () => {
    const h = await harness({ allow: ['u1'] })
    const runId = randomUUID()
    await h.call('POST', '/migration', 'u1', { action: 'start', runId })
    // The race: the run fails after the fence pre-check and the Firestore write,
    // before the catalog fence. The catalog then refuses the fence.
    const original = h.store.fenceMigration.bind(h.store)
    h.store.fenceMigration = async (uid, id) => {
      await h.store.failMigration(uid, id, 'copy stopped')
      return original(uid, id)
    }
    expect(await h.call('POST', '/migration', 'u1', { action: 'fence', runId }))
      .toEqual({ status: 409, body: { error: 'migration_state', state: 'failed' } })
    h.store.fenceMigration = original
    expect(h.fenceValues.get('u1')).toBe('vault')
    expect(await h.store.getAccount('u1')).toMatchObject({ backend: 'firestore', migrationState: 'failed', writesPaused: false })

    // Rollback of the failed run reopens Firestore, and repeating it is safe.
    for (let i = 0; i < 2; i++) {
      const res = await h.call('POST', '/migration', 'u1', { action: 'rollback', runId })
      expect(res.status).toBe(200)
      expect(res.body).toMatchObject({ backend: 'firestore', migrationState: 'failed', writesPaused: false, runId, runState: 'failed' })
      expect(h.fenceValues.get('u1')).toBe('firestore')
    }
    // So does a repeated fail.
    h.fenceValues.set('u1', 'vault')
    expect((await h.call('POST', '/migration', 'u1', { action: 'fail', runId, error: 'again' })).body).toMatchObject({ runState: 'failed' })
    expect(h.fenceValues.get('u1')).toBe('firestore')
  })

  it('clears a fence when the migrator gives up after a crash between the two fence writes', async () => {
    const h = await harness({ allow: ['u1'] })
    const runId = randomUUID()
    await h.call('POST', '/migration', 'u1', { action: 'start', runId })
    const original = h.store.fenceMigration.bind(h.store)
    h.store.fenceMigration = async () => { throw new CatalogUnavailableError() }
    expect((await h.call('POST', '/migration', 'u1', { action: 'fence', runId })).status).toBe(503)
    h.store.fenceMigration = original
    expect(h.fenceValues.get('u1')).toBe('vault')

    const failed = await h.call('POST', '/migration', 'u1', { action: 'fail', runId, error: 'gave up' })
    expect(failed.body).toMatchObject({ migrationState: 'failed', runState: 'failed' })
    expect(h.fenceValues.get('u1')).toBe('firestore')
  })

  it('never reopens Firestore while the catalog is fenced, switched or on the vault', async () => {
    const h = await harness({ allow: ['u1'] })
    const stale = randomUUID()
    const live = randomUUID()
    await h.call('POST', '/migration', 'u1', { action: 'start', runId: stale })
    await h.call('POST', '/migration', 'u1', { action: 'start', runId: live })
    await h.call('POST', '/migration', 'u1', { action: 'fence', runId: live })

    // Failing or rolling back another run while one run holds the fence.
    expect((await h.call('POST', '/migration', 'u1', { action: 'fail', runId: stale, error: 'x' })).status).toBe(200)
    expect(h.fenceValues.get('u1')).toBe('vault')
    expect(await h.call('POST', '/migration', 'u1', { action: 'rollback', runId: stale }))
      .toEqual({ status: 409, body: { error: 'migration_state', state: 'failed' } })
    expect(h.fenceValues.get('u1')).toBe('vault')

    await h.call('POST', '/migration', 'u1', { action: 'counts', runId: live, counts })
    await h.call('POST', '/migration', 'u1', { action: 'switch', runId: live })
    await h.call('POST', '/revisions', 'u1', commit(1, [item('e1')]))
    for (const action of ['rollback', 'fail']) {
      expect((await h.call('POST', '/migration', 'u1', { action, runId: stale, error: 'x' })).status).toBe(409)
      expect(h.fenceValues.get('u1')).toBe('vault')
    }
    expect(h.events.filter((e) => e === 'firestore:firestore')).toEqual([])
  })

  it('closes Firestore again when a fence lands while a reopen is in flight', async () => {
    const h = await harness({ allow: ['u1'] })
    const stale = randomUUID()
    const live = randomUUID()
    await h.call('POST', '/migration', 'u1', { action: 'start', runId: stale })
    await h.call('POST', '/migration', 'u1', { action: 'fail', runId: stale, error: 'x' })
    await h.call('POST', '/migration', 'u1', { action: 'start', runId: live })
    // The catalog fence of the live run commits right after the reopen check.
    const original = h.store.getAccount.bind(h.store)
    let reads = 0
    h.events.length = 0
    h.store.getAccount = async (uid) => {
      const account = await original(uid)
      if (++reads === 1) await h.store.fenceMigration(uid, live)
      return account
    }
    expect((await h.call('POST', '/migration', 'u1', { action: 'rollback', runId: stale })).status).toBe(409)
    h.store.getAccount = original
    expect(h.events.filter((e) => e.startsWith('firestore:'))).toEqual(['firestore:firestore', 'firestore:vault'])
    expect(h.fenceValues.get('u1')).toBe('vault')
  })

  it('keeps Firestore fenced and asks for a reconcile when rolling back after a vault write', async () => {
    const h = await harness({ allow: ['u1'] })
    const runId = randomUUID()
    await h.call('POST', '/migration', 'u1', { action: 'start', runId })
    await h.call('POST', '/migration', 'u1', { action: 'fence', runId })
    await h.call('POST', '/migration', 'u1', { action: 'counts', runId, counts })
    await h.call('POST', '/migration', 'u1', { action: 'switch', runId })
    await h.call('POST', '/revisions', 'u1', commit(1, [item('e1')]))

    const rolled = await h.call('POST', '/migration', 'u1', { action: 'rollback', runId })
    expect(rolled.status).toBe(409)
    expect(rolled.body).toMatchObject({
      error: 'reconcile_required', backend: 'vault', migrationState: 'switched', writesPaused: true, runId, runState: 'switched',
    })
    expect(h.fenceValues.get('u1')).toBe('vault')
    expect((await h.call('POST', '/revisions', 'u1', commit(2, [item('e2')]))).status).toBe(423)
  })

  it('records a failed run and validates the request', async () => {
    const h = await harness()
    const runId = randomUUID()
    await h.call('POST', '/migration', 'u1', { action: 'start', runId })
    const failed = await h.call('POST', '/migration', 'u1', { action: 'fail', runId, error: 'copy stopped at journal 12' })
    expect(failed.body).toMatchObject({ migrationState: 'failed', runState: 'failed' })
    expect((await h.store.getMigrationRun('u1', runId))!.error).toBe('copy stopped at journal 12')

    for (const body of [
      { action: 'explode', runId }, { action: 'start', runId: 'not-a-uuid' }, { action: 'start' },
      { action: 'checkpoint', runId: randomUUID(), checkpoint: [] }, [],
    ]) {
      const res = await h.call('POST', '/migration', 'u1', body)
      expect([JSON.stringify(body), res.status === 400 || res.status === 404]).toEqual([JSON.stringify(body), true])
    }
    expect((await h.call('POST', '/migration', 'u1', { action: 'explode', runId })).body.error).toBe('invalid_request')
  })
})

it('requires authentication and validates file filters before selecting owner rows', async () => {
  const store = new SqlCatalogStore({} as any)
  const find = vi.spyOn(store, 'findFiles').mockResolvedValue([])
  const { call } = await harness({ store })
  expect((await call('POST', '/index', null, {})).status).toBe(401)
  expect((await call('POST', '/index', 'u1', { uid: 'u2' })).status).toBe(400)
  expect((await call('POST', '/index', 'u1', { linksTo: '../a' })).status).toBe(400)
  expect(find).not.toHaveBeenCalled()
  expect((await call('POST', '/index', 'u1', { linksTo: 'a' })).body).toEqual({ files: [], next: null })
  expect(find).toHaveBeenCalledWith('u1', { linksTo: 'a' })
})
