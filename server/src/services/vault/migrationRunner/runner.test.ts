// TEMPORARY (vault migration runner). Delete with the rest of this folder.

import { afterEach, describe, expect, it, vi } from 'vitest'
import { MemoryCatalogStore } from '../catalogStore.memory'
import { createFirestoreFence, JOURNAL_STORE_FIELD } from '../migrationState'
import { VaultHttpError } from '../sync'
import { serverRunId } from './catalogApi.ts'
import { MigrationRunner, RUN_STAGES, summarizeFindings, type RunView, type RunnerDeps } from './runner.ts'
import { createS3VaultStore } from './s3Store.ts'
import {
  FakeFirestore, FakeS3, T0, TEST_KEY_BYTES, WRONG_KEY_BASE64, seedAccount, seedEntry, seedMessage,
  type SeedOptions, type Seeded,
} from './testSupport.ts'
import { sealField, conversationMessages, isMessages, liveRecords, openEntry, openMessage, readVault } from './vendor/argo-vault/src/index.ts'
import { countVault, type MigrationCheckpoint, type ProgressEvent } from './vendor/argo-vault-migrate/src/index.ts'

const UID = 'synthetic-user-1'
// Match production by refusing incomplete media.
const SMALL = { pageSize: 5, recordsPerCommit: 8, maxMissingMedia: 0 }

interface World {
  db: FakeFirestore
  s3: FakeS3
  catalog: MemoryCatalogStore
  seeded: Seeded
  /** A runner over the same Firestore, storage and catalog: a new one is a restarted process. */
  runner(extra?: Partial<RunnerDeps>): MigrationRunner
  /** Values written to users/{uid}.journalStore, in order. */
  fenceWrites(): unknown[]
  vault(): Promise<Awaited<ReturnType<typeof readVault>>>
}

async function world(options: SeedOptions = {}, allowed: string[] = [UID]): Promise<World> {
  const db = new FakeFirestore()
  const s3 = new FakeS3()
  const catalog = new MemoryCatalogStore()
  const seeded = await seedAccount(db, s3, UID, options)
  let clock = T0
  const base: RunnerDeps = {
    getStore: () => catalog,
    fence: createFirestoreFence(db as never),
    allowList: new Set(allowed),
    firestore: db,
    sdk: db.sdk,
    s3: s3.client,
    bucket: 'test-bucket',
    now: () => (clock += 1000),
    tuning: SMALL,
  }
  return {
    db, s3, catalog, seeded,
    runner: (extra = {}) => new MigrationRunner({ ...base, ...extra }),
    fenceWrites: () => db.writes.map((w) => w.data[JOURNAL_STORE_FIELD]),
    vault: () => readVault(
      createS3VaultStore({ client: s3.client, bucket: 'test-bucket', uid: UID, authorizePut: async () => {} }),
      seeded.dek,
    ),
  }
}

async function messageTexts(w: World, conversationId: string): Promise<string[]> {
  const out: string[] = []
  for (const m of conversationMessages((await w.vault()).state, conversationId)) out.push((await openMessage(w.seeded.dek, m)).text)
  return out
}

async function refusal(promise: Promise<unknown>): Promise<{ status: number; code: string }> {
  try {
    await promise
  } catch (err) {
    if (err instanceof VaultHttpError) return { status: err.status, code: err.code }
    throw err
  }
  throw new Error('expected a refusal')
}

/** Nothing in Firestore changed except the server-owned fence field of the user document. */
function expectOnlyFenceWrites(w: World): void {
  for (const write of w.db.writes) {
    expect(write.path).toBe(`users/${UID}`)
    expect(Object.keys(write.data)).toEqual([JOURNAL_STORE_FIELD])
  }
}

async function expectSwitched(w: World, counts = w.seeded.counts): Promise<void> {
  const account = await w.catalog.getAccount(UID)
  expect(account).toMatchObject({ backend: 'vault', migrationState: 'switched', writesPaused: false, storageGeneration: 1 })
  const snapshot = await w.vault()
  expect(countVault(snapshot.state)).toEqual(counts)
  expect(snapshot.revision).toBe(account!.headRevision)
  // No message twice, in any conversation.
  const ids = liveRecords(snapshot.state).filter(isMessages).flatMap((r) => r.messages.map((m) => `${r.conversationId}/${m.id}`))
  expect(new Set(ids).size).toBe(ids.length)
  expect(w.db.peek('users', UID)![JOURNAL_STORE_FIELD]).toBe('vault')
  expectOnlyFenceWrites(w)
}

function quiet(): void {
  vi.spyOn(console, 'log').mockImplementation(() => {})
  vi.spyOn(console, 'error').mockImplementation(() => {})
}
afterEach(() => {
  vi.restoreAllMocks()
})

describe('server-side vault migration runner', () => {
  it('runs copy, verify, fence, delta and switch in one call', async () => {
    quiet()
    const w = await world()
    const seen: RunView[] = []
    const tracked = w.runner({ allowList: null, onProgress: (_e, view) => void seen.push(view) })
    // What a client polling GET would see, sampled at every Firestore read.
    w.db.beforeRead = () => void tracked.status(UID).then((view) => seen.push(view), () => {})
    expect(await tracked.status(UID)).toMatchObject({ runId: null, state: 'idle', dryRun: false })

    const key = TEST_KEY_BYTES()
    const started = await tracked.start(UID, key, false)
    expect(started).toMatchObject({ runId: serverRunId(UID, 1), state: 'running' })
    // The caller's key bytes are gone as soon as the call returns.
    expect([...key].every((b) => b === 0)).toBe(true)
    await tracked.settled()

    const end = await tracked.status(UID)
    expect(end).toEqual({ runId: serverRunId(UID, 1), state: 'done', stage: 'switching', done: 0, total: 0, error: null, dryRun: false })
    await expectSwitched(w)

    // The copy opens with the key the clients use.
    const snapshot = await w.vault()
    const entry = liveRecords(snapshot.state).find((r) => r.id === 'j-00003')!
    expect((await openEntry(w.seeded.dek, entry as never)).fields.content).toBe(w.seeded.entryText('j-00003'))
    expect(await messageTexts(w, 'c-0001')).toEqual(Array.from({ length: 9 }, (_, m) => `message ${m} of conversation 1`))

    // Stages a client can show, with counts.
    const stages = [...new Set(seen.map((v) => v.stage))]
    for (const stage of stages) expect(RUN_STAGES).toContain(stage)
    expect(stages).toEqual(expect.arrayContaining([
      'copying_profile', 'copying_entries', 'copying_conversations', 'copying_messages', 'copying_reports',
      'copying_memories', 'verifying', 'copying_changes', 'switching',
    ]))
    expect(seen.find((v) => v.stage === 'copying_entries')).toMatchObject({ total: 12 })
    expect(seen.filter((v) => v.stage === 'copying_entries').at(-1)).toMatchObject({ done: 12, total: 12 })

    // Storage: only new vault objects were written, media stayed in place and was never fetched.
    expect(w.s3.puts.length).toBeGreaterThan(0)
    for (const key of w.s3.puts) expect(key.startsWith(`users/${UID}/vault/`)).toBe(true)
    for (const key of w.s3.gets) expect(key.startsWith(`users/${UID}/vault/`)).toBe(true)
    expect(w.s3.objects.get(`users/${UID}/${w.seeded.media[0]}`)!.bytes.length).toBe(900)
    // Another account's document in the same collection was never part of a page.
    expect(liveRecords((await w.vault()).state).some((r) => r.id === 'j-other')).toBe(false)
  })

  it('refuses an account that is already on its vault, and reads as done', async () => {
    quiet()
    const w = await world()
    const runner = w.runner()
    await runner.start(UID, TEST_KEY_BYTES(), false)
    await runner.settled()
    expect(await refusal(runner.start(UID, TEST_KEY_BYTES(), false))).toEqual({ status: 409, code: 'already_on_vault' })
    expect(await refusal(runner.start(UID, TEST_KEY_BYTES(), true))).toEqual({ status: 409, code: 'already_on_vault' })
    // A restarted process says the same from the catalog alone.
    expect(await w.runner().status(UID)).toMatchObject({ state: 'done', runId: serverRunId(UID, 1) })
  })

  it('refuses an account that is not on the allow list, before reading anything', async () => {
    const w = await world({}, [])
    const runner = w.runner()
    expect(await refusal(runner.start(UID, TEST_KEY_BYTES(), false))).toEqual({ status: 403, code: 'migration_not_allowed' })
    expect(await refusal(runner.status(UID))).toEqual({ status: 403, code: 'migration_not_allowed' })
    expect(w.db.reads).toBe(0)
    expect(w.s3.puts).toEqual([])
    expect(await w.catalog.getAccount(UID)).toBeNull()
  })

  it('answers vault_unavailable without a catalog', async () => {
    const w = await world()
    const runner = w.runner({ getStore: () => null })
    expect(await refusal(runner.start(UID, TEST_KEY_BYTES(), false))).toEqual({ status: 503, code: 'vault_unavailable' })
    expect(await refusal(runner.status(UID))).toEqual({ status: 503, code: 'vault_unavailable' })
  })

  it('refuses a wrong key before anything is written', async () => {
    const w = await world()
    const runner = w.runner()
    const wrong = Buffer.from(WRONG_KEY_BASE64(), 'base64')
    expect(await refusal(runner.start(UID, wrong, false))).toEqual({ status: 400, code: 'data_key_rejected' })
    expect([...wrong].every((b) => b === 0)).toBe(true)
    expect(w.s3.puts).toEqual([])
    expect(w.db.writes).toEqual([])
    expect(await w.catalog.getAccount(UID)).toBeNull()
    expect(await w.catalog.getMigrationRun(UID, serverRunId(UID, 1))).toBeNull()
    expect(await runner.status(UID)).toMatchObject({ state: 'idle' })
    // The same for a dry run.
    expect(await refusal(runner.start(UID, Buffer.from(WRONG_KEY_BASE64(), 'base64'), true))).toEqual({ status: 400, code: 'data_key_rejected' })
  })

  it('checks the key against the vault header once one exists', async () => {
    quiet()
    const w = await world()
    let stopped = false
    const first = w.runner({
      onProgress: (event: ProgressEvent) => {
        if (!stopped && event.phase === 'copy') { stopped = true; first.stop() }
      },
    })
    await first.start(UID, TEST_KEY_BYTES(), false)
    await first.settled()
    expect(w.s3.objects.has(`users/${UID}/vault/vault.json`)).toBe(true)
    const puts = w.s3.puts.length
    const reads = w.db.reads
    const second = w.runner()
    expect(await refusal(second.start(UID, Buffer.from(WRONG_KEY_BASE64(), 'base64'), false))).toEqual({ status: 400, code: 'data_key_rejected' })
    expect(w.s3.puts.length).toBe(puts)
    // The header answered: no Firestore sample was needed.
    expect(w.db.reads).toBe(reads)
  })

  it('refuses a key it has no ciphertext to test against', async () => {
    const db = new FakeFirestore()
    const s3 = new FakeS3()
    db.seed('users', UID, { displayName: 'Empty' })
    const runner = new MigrationRunner({
      getStore: () => new MemoryCatalogStore(), fence: createFirestoreFence(db as never), allowList: new Set([UID]),
      firestore: db, sdk: db.sdk, s3: s3.client, bucket: 'b',
    })
    expect(await refusal(runner.start(UID, TEST_KEY_BYTES(), false))).toEqual({ status: 400, code: 'data_key_unverifiable' })
    expect(s3.puts).toEqual([])
    expect(db.writes).toEqual([])
  })

  it('opens an empty account only with its own enrollment check and recovery slot', async () => {
    const w = await world()
    const user = w.db.peek('users', UID)!
    const recovery = (user.wrappedKeys as any).recovery
    w.db.clearDocuments()
    w.db.seed('users', UID, { wrappedKeys: { recovery }, displayName: 'Fresh' })
    const context = ['argo.enrollment.v1', UID, recovery.iv, recovery.ct, recovery.tag].join(':')
    const check = await sealField(w.seeded.dek, UID, context)
    const runner = w.runner({ enrollmentCheck: async uid => uid === UID ? check : undefined })
    expect(await refusal(runner.start(UID, Buffer.from(WRONG_KEY_BASE64(), 'base64'), false)))
      .toMatchObject({ code: 'data_key_rejected' })
    w.db.seed('journals', 'old', { userId: UID })
    expect(await refusal(runner.start(UID, TEST_KEY_BYTES(), false))).toMatchObject({ code: 'data_key_unverifiable' })
    expect(w.s3.puts).toEqual([])
    w.db.remove('journals', 'old')
    await runner.start(UID, TEST_KEY_BYTES(), false)
    await runner.settled()
    expect(await runner.status(UID)).toMatchObject({ state: 'done' })
    expect(await w.catalog.getAccount(UID)).toMatchObject({ backend: 'vault', storageKind: 'argo_s3' })
    expect((await w.vault()).state).toBeDefined()
  })

  it('a dry run writes nothing', async () => {
    quiet()
    const w = await world()
    const runner = w.runner()
    const started = await runner.start(UID, TEST_KEY_BYTES(), true)
    expect(started.state).toBe('running')
    await runner.settled()
    expect(await runner.status(UID)).toMatchObject({ runId: started.runId, state: 'done', error: null, dryRun: true })
    expect(w.s3.puts).toEqual([])
    expect(w.db.writes).toEqual([])
    expect(await w.catalog.getAccount(UID)).toBeNull()
    expect(w.s3.heads).toBeGreaterThan(0)
    // The real run still starts as the first run.
    const real = await runner.start(UID, TEST_KEY_BYTES(), false)
    expect(real).toMatchObject({ runId: serverRunId(UID, 1), state: 'running' })
    await runner.settled()
    await expectSwitched(w)
  })

  it('a dry run reports what would block the migration', async () => {
    quiet()
    const w = await world()
    w.s3.objects.delete(`users/${UID}/${w.seeded.media[0]}`)
    const runner = w.runner()
    await runner.start(UID, TEST_KEY_BYTES(), true)
    await runner.settled()
    const view = await runner.status(UID)
    expect(view).toMatchObject({ state: 'failed', dryRun: true })
    expect(view.error).toMatch(/media files of this account are missing/)
    expect(w.s3.puts).toEqual([])
  })

  it('concurrent starts return the same run, and a second account waits', async () => {
    quiet()
    const w = await world({}, [UID, 'other-user'])
    const runner = w.runner()
    const [a, b] = await Promise.all([
      runner.start(UID, TEST_KEY_BYTES(), false),
      runner.start(UID, TEST_KEY_BYTES(), false),
    ])
    expect(a.runId).toBe(b.runId)
    expect(a.state).toBe('running')
    const c = await runner.start(UID, TEST_KEY_BYTES(), false)
    expect(c).toMatchObject({ runId: a.runId, state: 'running' })
    expect(await refusal(runner.start('other-user', TEST_KEY_BYTES(), false))).toEqual({ status: 503, code: 'migration_busy' })
    expect(await runner.status(UID)).toMatchObject({ runId: a.runId, state: 'running' })
    await runner.settled()
    await expectSwitched(w)
    // One run row, one start.
    expect(await w.catalog.getMigrationRun(UID, serverRunId(UID, 2))).toBeNull()
  })

  it('continues from the checkpoint after a restart at every step, without reading collections again', async () => {
    quiet()
    let steps = 0
    let checkedCursor = false
    let checkedDone = false
    for (let stopAt = 1; stopAt < 200; stopAt++) {
      const w = await world()
      let events = 0
      const first = w.runner({ onProgress: () => { if (++events === stopAt) first.stop() } })
      await first.start(UID, TEST_KEY_BYTES(), false)
      await first.settled()
      if (events < stopAt) {
        // The run finished before the stop point: every step has been covered.
        await expectSwitched(w)
        steps = stopAt - 1
        break
      }
      const runId = serverRunId(UID, 1)
      const row = await w.catalog.getMigrationRun(UID, runId)
      const switched = row!.state === 'switched'
      // A new runner is a restarted process: it knows nothing but the catalog.
      const second = w.runner()
      const after = await second.status(UID)
      if (switched) {
        expect(after).toMatchObject({ runId, state: 'done' })
        await expectSwitched(w)
        continue
      }
      expect(after).toMatchObject({ runId, state: 'interrupted', error: null })
      expect(RUN_STAGES).toContain(after.stage)

      const cp = (row!.checkpoint as { runner?: MigrationCheckpoint }).runner
      const pagesBefore = w.db.pages.length
      const resumed = await second.start(UID, TEST_KEY_BYTES(), false)
      expect(resumed).toMatchObject({ runId, state: 'running' })
      await second.settled()
      expect(await second.status(UID)).toMatchObject({ runId, state: 'done' })
      await expectSwitched(w)
      expect(await w.catalog.getMigrationRun(UID, serverRunId(UID, 2))).toBeNull()

      // Entries the checkpoint already covers are not read again by the copy.
      const journalDocs = w.db.pages.slice(pagesBefore).filter((p) => p.path === 'journals').reduce((n, p) => n + p.docs, 0)
      if (cp?.done.journals) {
        expect(journalDocs).toBe(0)
        checkedDone = true
      } else if (cp?.cursors.journals) {
        expect(journalDocs).toBe(w.seeded.counts.entry - cp.source.entry)
        checkedCursor = true
      }
    }
    expect(steps).toBeGreaterThan(10)
    expect(checkedCursor).toBe(true)
    expect(checkedDone).toBe(true)
  }, 120_000)

  it('picks up what was written to Firestore during the copy in the delta', async () => {
    quiet()
    const w = await world()
    let wroteEntry = false
    let wroteMessage = false
    const runner = w.runner({
      onProgress: async (event: ProgressEvent) => {
        // The copy has passed this ID: only the delta can find the entry.
        if (!wroteEntry && event.phase === 'copy' && event.collection === 'journals') {
          wroteEntry = true
          await seedEntry(w.db, w.seeded, 'a-written-during-copy', 'Written while the copy ran.', T0 + 500)
        }
        if (!wroteMessage && event.phase === 'verify' && event.step === 'verified') {
          wroteMessage = true
          await seedMessage(w.db, w.seeded, 'c-0000', 'zz-late', 'A late message.', T0 + 700)
        }
      },
    })
    await runner.start(UID, TEST_KEY_BYTES(), false)
    await runner.settled()
    expect(wroteEntry && wroteMessage).toBe(true)
    expect(await runner.status(UID)).toMatchObject({ state: 'done' })
    const counts = { ...w.seeded.counts, entry: w.seeded.counts.entry + 1, message: w.seeded.counts.message + 1 }
    await expectSwitched(w, counts)
    const snapshot = await w.vault()
    const entry = liveRecords(snapshot.state).find((r) => r.id === 'a-written-during-copy')!
    expect((await openEntry(w.seeded.dek, entry as never)).fields.content).toBe('Written while the copy ran.')
    const messages = await messageTexts(w, 'c-0000')
    expect(messages.at(-1)).toBe('A late message.')
    expect(messages).toHaveLength(10)
  })

  it('a failed verify leaves the account open and unfenced', async () => {
    quiet()
    const w = await world()
    // A media file the entries name is gone: the verification must refuse the copy.
    w.s3.objects.delete(`users/${UID}/${w.seeded.media[0]}`)
    const runner = w.runner({ tuning: undefined, allowList: null })
    await runner.start(UID, TEST_KEY_BYTES(), false)
    await runner.settled()
    const view = await runner.status(UID)
    expect(view).toMatchObject({ runId: serverRunId(UID, 1), state: 'failed', dryRun: false })
    expect(view.error).toMatch(/media files of this account are missing.*not switched/)
    const account = await w.catalog.getAccount(UID)
    expect(account).toMatchObject({ backend: 'firestore', migrationState: 'failed', writesPaused: false, storageGeneration: 0 })
    expect(w.fenceWrites()).not.toContain('vault')
    expect(w.db.peek('users', UID)![JOURNAL_STORE_FIELD] ?? 'firestore').toBe('firestore')
    expectOnlyFenceWrites(w)
    // A restarted process reports the same, in plain words.
    const restarted = await w.runner().status(UID)
    expect(restarted).toMatchObject({ state: 'failed' })
    expect(restarted.error).toMatch(/media files of this account are missing/)

    // Once the cause is gone the next call is a new run, and it goes through.
    w.s3.seed(`users/${UID}/${w.seeded.media[0]}`, new Uint8Array(900).fill(3))
    const again = await runner.start(UID, TEST_KEY_BYTES(), false)
    expect(again).toMatchObject({ runId: serverRunId(UID, 2), state: 'running' })
    await runner.settled()
    await expectSwitched(w)
  })

  it('a failure after the fence rolls back, clears the fence and leaves the account writable', async () => {
    quiet()
    const w = await world()
    const runner = w.runner({
      onProgress: (event: ProgressEvent) => {
        // Firestore stops answering once old writers are fenced: the delta cannot finish.
        if (event.phase === 'fence') w.db.beforeRead = () => { throw new Error('unavailable') }
      },
    })
    await runner.start(UID, TEST_KEY_BYTES(), false)
    await runner.settled()
    expect(await runner.status(UID)).toMatchObject({ state: 'failed' })
    expect(await w.catalog.getAccount(UID)).toMatchObject({ backend: 'firestore', migrationState: 'rolled_back', writesPaused: false })
    expect(w.fenceWrites()).toContain('vault')
    expect(w.fenceWrites().at(-1)).toBe('firestore')
    expect(w.db.peek('users', UID)![JOURNAL_STORE_FIELD]).toBe('firestore')
    expectOnlyFenceWrites(w)
  })

  it('a storage failure during the copy fails the run without switching', async () => {
    quiet()
    const w = await world()
    let puts = 0
    w.s3.before = (op) => {
      if (op === 'PutObjectCommand' && ++puts === 4) throw Object.assign(new Error('down'), { $metadata: { httpStatusCode: 503 } })
    }
    const runner = w.runner()
    await runner.start(UID, TEST_KEY_BYTES(), false)
    await runner.settled()
    const view = await runner.status(UID)
    expect(view.state).toBe('failed')
    expect(view.error).toMatch(/Storage did not answer as expected.*not switched/)
    expect(await w.catalog.getAccount(UID)).toMatchObject({ backend: 'firestore', writesPaused: false })
    expect(w.fenceWrites()).not.toContain('vault')
  })

  it('never holds more than one page of a collection, and never a media object', async () => {
    quiet()
    const w = await world({ entries: 40 })
    const runner = w.runner()
    await runner.start(UID, TEST_KEY_BYTES(), false)
    await runner.settled()
    await expectSwitched(w)
    expect(Math.max(...w.db.pages.map((p) => p.docs))).toBeLessThanOrEqual(SMALL.pageSize)
    // Each entry was read once by the copy; the delta found nothing to read again.
    const journalDocs = w.db.pages.filter((p) => p.path === 'journals').reduce((n, p) => n + p.docs, 0)
    expect(journalDocs).toBeLessThanOrEqual(40 + 5)
    expect(runner.usage(UID)!.reads).toBe(w.db.reads)
  })
})

describe('object size bounds of the storage adapter', () => {
  const answering = (ContentLength: number) => ({
    send: async () => ({ ContentLength, ETag: '"e"', Body: { transformToByteArray: async () => new Uint8Array(1) } }),
  }) as never
  const storeFor = (length: number) =>
    createS3VaultStore({ client: answering(length), bucket: 'test-bucket', uid: UID, authorizePut: async () => {} })
  const checkpoint = `vault/checkpoints/000000000008-${'a'.repeat(32)}`

  it('reads a checkpoint larger than a segment may be, because it holds the whole journal', async () => {
    expect((await storeFor(12 * 1024 * 1024).get(checkpoint))?.etag).toBe('"e"')
  })

  it('refuses a checkpoint past its own bound, and any other oversized object', async () => {
    await expect(storeFor(65 * 1024 * 1024).get(checkpoint)).rejects.toMatchObject({ name: 'StorageError', status: 413 })
    await expect(storeFor(9 * 1024 * 1024).get('vault/current')).rejects.toMatchObject({ name: 'StorageError', status: 413 })
  })
})

describe('findings summary of a blocked run', () => {
  it('reports numbers per finding and never a document ID or an object key', () => {
    const report = {
      blockers: [{ code: 'quarantine', message: 'x' }, { code: 'missing_media', message: 'a' }, { code: 'missing_media', message: 'b' }],
      source: { entry: 10, conversation: 2 },
      vault: { entry: 8, conversation: 2 },
      quarantine: [
        { path: 'journals', id: 'SECRETDOC1', reason: 'decrypt_failed:text' },
        { path: 'journals', id: 'SECRETDOC2', reason: 'decrypt_failed:text' },
        { path: 'chats/SECRETCHAT/messages', id: 'SECRETMSG', reason: 'missing_field:role' },
      ],
      refusedMedia: [{ path: 'journals', id: 'SECRETDOC3', key: 'elsewhere/SECRETKEY.m4a', reason: 'outside_account' }],
      pendingRecordings: ['SECRETCHAT'],
      media: { refs: 5, checked: 5, missing: ['journals/SECRETDOC/SECRETFILE.m4a', 'voice/SECRETFILE.wav'] },
    } as unknown as Parameters<typeof summarizeFindings>[0]
    const out = summarizeFindings(report)
    expect(JSON.stringify(out)).not.toContain('SECRET')
    expect(out).toMatchObject({
      blockers: { quarantine: 1, missing_media: 2 },
      countDiff: { entry: '10>8' },
      quarantine: { 'journals decrypt_failed:text': 2, 'chats/*/messages missing_field:role': 1 },
      refusedMedia: { 'journals outside_account': 1 },
      pendingRecordings: 1,
      media: { missing: { 'journals.m4a': 1, 'voice.wav': 1 } },
    })
  })
})
