// TEMPORARY (vault migration runner). Delete with the rest of this folder, and
// the `test:vault-migration-emulator` script in package.json.
//
// The runner against the Firestore emulator through the real Firebase Admin
// SDK: `npm run test:vault-migration-emulator`. Skipped when no emulator runs.
// Storage and the catalog stay in memory. A demo project never reaches a real
// backend, and the test refuses an emulator address that is not on loopback.

import admin from 'firebase-admin'
import { afterAll, describe, expect, it, vi } from 'vitest'
import { MemoryCatalogStore } from '../catalogStore.memory'
import { createFirestoreFence, JOURNAL_STORE_FIELD } from '../migrationState'
import type { AdminFirestore } from './adminReader.ts'
import { MigrationRunner, type RunnerDeps } from './runner.ts'
import { createS3VaultStore } from './s3Store.ts'
import { FakeS3, FakeTimestamp, T0, TEST_KEY_BYTES, WRONG_KEY_BASE64, seedAccount, ts } from './testSupport.ts'
import { liveRecords, openEntry, readVault, sealField } from './vendor/argo-vault/src/index.ts'
import { countVault, type ProgressEvent } from './vendor/argo-vault-migrate/src/index.ts'

const address = process.env.FIRESTORE_EMULATOR_HOST ?? ''
const loopback = /^(127\.0\.0\.1|localhost|\[::1\]):\d+$/.test(address)
const UID = 'synthetic-user-1'

const convert = (value: unknown): unknown => {
  if (value instanceof FakeTimestamp) return new admin.firestore.Timestamp(value.seconds, value.nanoseconds)
  if (Array.isArray(value)) return value.map(convert)
  if (value && typeof value === 'object') return Object.fromEntries(Object.entries(value).map(([k, v]) => [k, convert(v)]))
  return value
}

describe.skipIf(!loopback)('server-side vault migration runner on the Firestore emulator', () => {
  const apps: admin.app.App[] = []
  let serial = 0

  /** A project of its own per test, so two seeds never share a document. */
  async function world(tuning = { pageSize: 5, recordsPerCommit: 8 }) {
    const app = admin.initializeApp({ projectId: `demo-argo-vault-runner-${process.pid}-${serial++}` }, `runner-${serial}-${Date.now()}`)
    apps.push(app)
    const db = app.firestore()
    const s3 = new FakeS3()
    const catalog = new MemoryCatalogStore()
    const pending: [string, string, Record<string, unknown>][] = []
    const seeded = await seedAccount({ seed: (path, id, data) => void pending.push([path, id, data]) }, s3, UID)
    for (const [path, id, data] of pending) await db.doc(`${path}/${id}`).set(convert(data) as Record<string, unknown>)
    let clock = T0
    const deps: RunnerDeps = {
      getStore: () => catalog,
      fence: createFirestoreFence(db as never),
      allowList: new Set([UID]),
      firestore: db as unknown as AdminFirestore,
      sdk: {
        documentId: () => admin.firestore.FieldPath.documentId(),
        timestampFromMillis: (ms) => admin.firestore.Timestamp.fromMillis(ms),
      },
      s3: s3.client,
      bucket: 'test-bucket',
      now: () => (clock += 1000),
      tuning,
    }
    const vault = () => readVault(
      createS3VaultStore({ client: s3.client, bucket: 'test-bucket', uid: UID, authorizePut: async () => {} }), seeded.dek,
    )
    return { db, s3, catalog, seeded, deps, vault }
  }

  afterAll(async () => {
    await Promise.all(apps.map((app) => app.delete()))
  })

  it('migrates a seeded account, picks up a write made during the copy, and changes only the fence field', async () => {
    vi.spyOn(console, 'log').mockImplementation(() => {})
    const w = await world()
    const before = (await w.db.doc(`users/${UID}`).get()).data()!
    let wrote = false
    const runner = new MigrationRunner({
      ...w.deps,
      onProgress: async (event: ProgressEvent) => {
        if (wrote || event.phase !== 'copy' || event.collection !== 'journals') return
        wrote = true
        // The copy has passed this ID: only the delta can find it.
        await w.db.doc('journals/a-written-during-copy').set(convert({
          userId: UID, type: 'text',
          title: await sealField(w.seeded.dek, 'Late', 'journals.title'),
          content: await sealField(w.seeded.dek, 'Written while the copy ran.', 'journals.content'),
          createdAt: ts(T0 + 500), updatedAt: ts(T0 + 500), media: [], wordCount: 5, excludeFromShare: false,
        }) as Record<string, unknown>)
      },
    })
    await runner.start(UID, TEST_KEY_BYTES(), false)
    await runner.settled()
    expect(await runner.status(UID)).toMatchObject({ state: 'done', error: null })
    expect(wrote).toBe(true)
    expect(await w.catalog.getAccount(UID)).toMatchObject({ backend: 'vault', migrationState: 'switched' })

    const snapshot = await w.vault()
    expect(countVault(snapshot.state)).toEqual({ ...w.seeded.counts, entry: w.seeded.counts.entry + 1 })
    const late = liveRecords(snapshot.state).find((r) => r.id === 'a-written-during-copy')!
    expect((await openEntry(w.seeded.dek, late as never)).fields.content).toBe('Written while the copy ran.')
    const first = liveRecords(snapshot.state).find((r) => r.id === 'j-00001')!
    expect((await openEntry(w.seeded.dek, first as never)).fields.content).toBe(w.seeded.entryText('j-00001'))
    // The other account's entry in the same collection is not in this vault.
    expect(liveRecords(snapshot.state).some((r) => r.id === 'j-other')).toBe(false)

    // Firestore: the user document differs by the fence field only, and no entry changed or disappeared.
    const after = (await w.db.doc(`users/${UID}`).get()).data()!
    expect(after[JOURNAL_STORE_FIELD]).toBe('vault')
    const { [JOURNAL_STORE_FIELD]: _fence, ...rest } = after
    expect(JSON.stringify(rest)).toBe(JSON.stringify(before))
    expect((await w.db.collection('journals').count().get()).data().count).toBe(w.seeded.counts.entry + 2)
    expect(runner.usage(UID)!.reads).toBeGreaterThan(0)
    vi.restoreAllMocks()
  }, 120_000)

  it('continues after a restart in the middle of the copy', async () => {
    vi.spyOn(console, 'log').mockImplementation(() => {})
    const w = await world()
    let events = 0
    const first = new MigrationRunner({ ...w.deps, onProgress: () => { if (++events === 4) first.stop() } })
    await first.start(UID, TEST_KEY_BYTES(), false)
    await first.settled()
    const second = new MigrationRunner(w.deps)
    expect(await second.status(UID)).toMatchObject({ state: 'interrupted' })
    await second.start(UID, TEST_KEY_BYTES(), false)
    await second.settled()
    expect(await second.status(UID)).toMatchObject({ state: 'done' })
    expect(countVault((await w.vault()).state)).toEqual(w.seeded.counts)
    vi.restoreAllMocks()
  }, 120_000)

  it('refuses a wrong key and a dry run writes nothing', async () => {
    vi.spyOn(console, 'log').mockImplementation(() => {})
    const w = await world()
    const runner = new MigrationRunner(w.deps)
    await expect(runner.start(UID, Buffer.from(WRONG_KEY_BASE64(), 'base64'), false)).rejects.toMatchObject({ status: 400, code: 'data_key_rejected' })
    await runner.start(UID, TEST_KEY_BYTES(), true)
    await runner.settled()
    expect(await runner.status(UID)).toMatchObject({ state: 'done', dryRun: true, error: null })
    expect(w.s3.puts).toEqual([])
    expect(await w.catalog.getAccount(UID)).toBeNull()
    expect((await w.db.doc(`users/${UID}`).get()).data()![JOURNAL_STORE_FIELD]).toBeUndefined()
    vi.restoreAllMocks()
  }, 120_000)
})
