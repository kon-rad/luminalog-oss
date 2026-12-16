// The migration scenarios, end to end.
//
// Source: the Firestore emulator when FIRESTORE_EMULATOR_HOST is set (run
// `npm run test:emulator`), read through the Firebase web SDK as the signed-in
// user with the repository's security rules enforced. Without the emulator the
// same scenarios run against an in-memory reader, and the suite name says so.
// Objects: the in-memory store of @argo/vault behind the object route's write
// gate. API: the server's own migration rules on its in-memory catalog store.

import { mkdtemp, mkdir, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import { afterAll, beforeAll, describe, expect, it } from 'vitest'
import {
  commit,
  conversationMessages,
  isMessages,
  liveRecords,
  MemoryObjectStore,
  openField,
  openMessage,
  readVault,
  tombstones,
  type RecordDraft,
} from '../../argo-vault/src/index.ts'
import { runCli } from '../../argo-vault/src/node/index.ts'
import {
  catalogDeltaFor,
  countVault,
  createMigrator,
  DOCUMENT_ID,
  MemoryCheckpointStore,
  MigrationApiError,
  MigrationNotAllowed,
  type FirestoreReader,
  type MigrationReport,
  type MigratorDeps,
  type MigratorOptions,
  type ProgressEvent,
  type SourcePageQuery,
} from '../src/index.ts'
import { createBackend, emulatorAddress, MemorySource, ts, type SourceBackend } from './support/backend.ts'
import { buildSeed, sealedFor, T0, TEST_RECOVERY_CODE, type Seed } from './support/seed.ts'
import { createTestServer, type GatedStore, type TestServer } from './support/server.ts'

const SMALL: MigratorOptions = { pageSize: 7, recordsPerCommit: 12 }

/** Collections without a vault mapping that stay on Firebase, besides persona data, in report order. */
const LEFT_GRAPH_IDS = [
  'graphCandidates', 'graphCandidateTombstones', 'graphOwnerMentionDecisions', 'graphOwnerRelationDecisions',
  'graphOwnerIdentities', 'graphOwnerRelationships', 'graphOwnerNotes', 'infoArchive',
]

let backend: SourceBackend
let serial = 0
const temp: string[] = []

function newUid(): string {
  return `u${Date.now().toString(36)}${(serial++).toString(36)}`
}

const sources = new WeakMap<Seed, SourceBackend>()
const opened: SourceBackend[] = []

/**
 * Seed one account. Each seed gets a source of its own (a separate emulator
 * project, or a separate in-memory source): the documents of the root
 * collections have the same IDs in every seed.
 */
async function seedInto(target?: SourceBackend, uid = newUid(), options: Parameters<typeof buildSeed>[1] = {}): Promise<Seed> {
  const source = target ?? createBackend()
  if (!target) opened.push(source)
  const seed = await buildSeed(uid, options)
  for (const d of seed.docs) await source.set(d.path, d.id, d.data)
  sources.set(seed, source)
  return seed
}

interface Harness {
  seed: Seed
  server: TestServer
  objects: MemoryObjectStore
  store: GatedStore
  checkpoints: MemoryCheckpointStore
  runId: string
  events: ProgressEvent[]
  deps(extra?: Partial<MigratorDeps>, options?: MigratorOptions): MigratorDeps
}

async function harness(seed: Seed, source: SourceBackend = sources.get(seed)!, serverOptions: { allowed?: boolean } = {}): Promise<Harness> {
  const server = await createTestServer(seed.uid, serverOptions)
  const objects = new MemoryObjectStore()
  for (const [ref, bytes] of seed.objects) await objects.put(ref, bytes)
  const runId = crypto.randomUUID()
  const store = server.gate(objects, runId)
  const checkpoints = new MemoryCheckpointStore()
  const events: ProgressEvent[] = []
  let clock = T0
  return {
    seed, server, objects, store, checkpoints, runId, events,
    deps: (extra = {}, options = {}) => ({
      uid: seed.uid,
      reader: source.reader(seed.uid),
      store,
      api: server.api,
      dek: seed.dek,
      now: () => (clock += 1000),
      runId,
      deviceId: 'test-device',
      checkpoints,
      options: { ...SMALL, ...options },
      onProgress: (event) => void events.push(event),
      ...extra,
    }),
  }
}

/** The stored vault read by the standalone reader: verify, then a plaintext export. */
async function standalone(objects: MemoryObjectStore): Promise<{ verify: string; files: Map<string, string>; dir: string }> {
  const root = await mkdtemp(join(tmpdir(), 'argo-migrate-'))
  temp.push(root)
  const vaultDir = join(root, 'vault-copy')
  for (const key of await objects.list('')) {
    const file = join(vaultDir, ...key.split('/'))
    await mkdir(dirname(file), { recursive: true })
    await writeFile(file, (await objects.get(key))!.bytes)
  }
  const out: string[] = []
  const io = { out: (line: string) => void out.push(line), err: (line: string) => void out.push(line), env: {} }
  const verifyCode = await runCli(['verify', vaultDir, '--code', TEST_RECOVERY_CODE], io)
  const verify = out.join('\n')
  expect(verifyCode, verify).toBe(0)
  const exportDir = join(root, 'export')
  const exportCode = await runCli(['export', vaultDir, exportDir, '--code', TEST_RECOVERY_CODE], io)
  expect(exportCode, out.join('\n')).toBe(0)
  const index = JSON.parse(await readFile(join(exportDir, 'index.json'), 'utf8')) as { items: { id: string; file: string }[] }
  const files = new Map<string, string>()
  for (const item of index.items) files.set(item.id, await readFile(join(exportDir, item.file), 'utf8'))
  return { verify, files, dir: exportDir }
}

/** Message IDs per conversation as the vault holds them, in order. */
async function vaultMessages(h: Harness): Promise<Map<string, { id: string; text: string }[]>> {
  const snapshot = await readVault(h.objects, h.seed.dek)
  const out = new Map<string, { id: string; text: string }[]>()
  for (const id of h.seed.chats.keys()) {
    const list: { id: string; text: string }[] = []
    for (const m of conversationMessages(snapshot.state, id)) list.push({ id: m.id, text: (await openMessage(h.seed.dek, m)).text })
    out.set(id, list)
  }
  return out
}

async function expectNoDuplicates(h: Harness): Promise<void> {
  const snapshot = await readVault(h.objects, h.seed.dek)
  const seen = new Set<string>()
  for (const record of liveRecords(snapshot.state)) {
    if (!isMessages(record)) continue
    for (const m of record.messages) {
      const key = `${record.conversationId}/${m.id}`
      expect(seen.has(key), `duplicate message ${key}`).toBe(false)
      seen.add(key)
    }
  }
  expect(seen.size).toBe(h.seed.counts.message)
  for (const [id, messages] of await vaultMessages(h)) expect(messages).toEqual(h.seed.chats.get(id)!.messages)
}

async function expectOnFirestore(h: Harness, runState: string): Promise<void> {
  const account = await h.server.account()
  expect(account.backend).toBe('firestore')
  expect(account.writesPaused ?? false).toBe(false)
  expect((await h.server.run(h.runId))?.state).toBe(runState)
  expect(h.server.calls).not.toContain('switch')
}

const codes = (report: MigrationReport): string[] => [...new Set(report.blockers.map((b) => b.code))].sort()

describe(`migration (${emulatorAddress() ? 'Firestore emulator, security rules enforced' : 'IN-MEMORY reader, the emulator was not running'})`, () => {
  let shared: Seed

  beforeAll(async () => {
    shared = await seedInto()
    backend = sources.get(shared)!
  })

  afterAll(async () => {
    await Promise.all(opened.map((source) => source.close()))
    await Promise.all(temp.map((dir) => rm(dir, { recursive: true, force: true })))
  })

  it.runIf(emulatorAddress() !== null)('the emulator enforces the security rules: another user cannot read this account', async () => {
    const stranger = backend.reader('someone-else')
    await expect(stranger.getDoc(`users/${shared.uid}`)).rejects.toMatchObject({ code: 'permission-denied' })
    await expect(
      stranger.getPage({ path: 'journals', filters: [{ field: 'userId', op: '==', value: shared.uid }], limit: 5 }),
    ).rejects.toMatchObject({ code: 'permission-denied' })
    await expect(stranger.getPage({ path: 'chats/c-long/messages', limit: 5 })).rejects.toMatchObject({ code: 'permission-denied' })
  })

  it('dry run reads and maps everything and writes nothing', async () => {
    const h = await harness(shared)
    const keysBefore = await h.objects.list('')
    const sourceBefore = await backend.dump(shared.paths)
    const report = await createMigrator(h.deps()).dryRun()

    expect(report.outcome).toBe('dry-run')
    expect(report.source).toEqual(shared.counts)
    expect(report.blockers).toEqual([])
    expect(report.quarantine).toEqual([])
    expect(report.refusedMedia).toEqual([])
    expect(report.vault).toBeNull()
    expect(report.media.refs).toBe(shared.objects.size)
    expect(report.media.missing).toEqual([])
    expect(report.media.bytes).toBe([...shared.objects.values()].reduce((n, b) => n + b.length, 0))
    expect(report.estimatedBytes.recordsPlaintext).toBeGreaterThan(10_000)
    expect(report.unmapped.filter((u) => u.count !== null && u.count > 0)).toEqual([])
    // Persona, graph and info archive data is never a blocker: it is listed as
    // left on Firebase, counted where a client can.
    expect(report.unmapped.filter((u) => u.leftOnFirebase).map((u) => [u.id, u.count, u.blocksSwitch])).toEqual([
      ['personaChats', 0, false],
      ['personaMemories', null, false],
      ...LEFT_GRAPH_IDS.map((id) => [id, 0, false]),
    ])
    expect(report.unmapped.some((u) => u.blocksSwitch)).toBe(false)
    // Nothing was written anywhere, and the API was never called.
    expect(h.store.written).toEqual([])
    expect(h.objects.writes).toBe(keysBefore.length)
    expect(await h.objects.list('')).toEqual(keysBefore)
    expect(h.server.calls).toEqual([])
    expect(await h.server.run(h.runId)).toBeNull()
    expect(await h.checkpoints.load(shared.uid)).toBeNull()
    expect(await backend.dump(shared.paths)).toBe(sourceBefore)
    // Every document once: 1 user doc + all documents + 10 probe counts + 1 index probe + last pages.
    const c = shared.counts
    const documents = 1 + c.entry + c.conversation + c.message + c.report + c.memory + c.state
    expect(report.firestoreReads.thisRun).toBeGreaterThanOrEqual(documents + 10)
    expect(report.firestoreReads.thisRun).toBeLessThanOrEqual(documents + 11 + 12)
    expect(report.firestoreReads.estimatedRemaining).toBeGreaterThan(report.firestoreReads.thisRun)
    console.log(`dry run: source ${JSON.stringify(report.source)}, reads ${report.firestoreReads.thisRun}, ` +
      `estimated for a full run ${report.firestoreReads.estimatedRemaining}, media ${report.media.refs} refs ${report.media.bytes} bytes, ` +
      `records ${report.estimatedBytes.recordsPlaintext} bytes`)
  })

  it('full migration switches, and the standalone reader verifies and exports the seeded plaintext', async () => {
    const h = await harness(shared)
    const sourceBefore = await backend.dump(shared.paths)
    let asked = 0
    const report = await createMigrator(h.deps({}, { confirmFence: async () => (asked++, true) })).migrate()

    expect(report.blockers).toEqual([])
    expect(report.outcome, report.error).toBe('switched')
    expect(asked).toBe(1)
    expect(report.source).toEqual(shared.counts)
    expect(report.vault).toEqual(shared.counts)
    expect(report.delta.recordsWritten).toBe(0)
    expect(report.delta.strategy.journals).toBe('narrow')

    const account = await h.server.account()
    expect(account.backend).toBe('vault')
    expect(account.storageGeneration).toBe(1)
    expect(account.headRevision).toBe(report.vaultRevision)
    expect(h.server.fenceLog.at(-1)).toBe('vault')
    expect((await h.server.run(h.runId))?.state).toBe('switched')
    // Order of the control calls.
    const control = h.server.calls.filter((c) => !c.startsWith('revisions') && c !== 'checkpoint')
    expect(control).toEqual(['start', 'counts', 'fence', 'counts', 'switch'])
    // Media was referenced in place: no object outside vault/ was written.
    expect(h.store.written.every((key) => key.startsWith('vault/'))).toBe(true)
    expect(h.store.heads).toBeGreaterThanOrEqual(shared.objects.size)
    // The source is byte for byte what it was.
    expect(await backend.dump(shared.paths)).toBe(sourceBefore)

    await expectNoDuplicates(h)
    const read = await standalone(h.objects)
    expect(read.verify).toMatch(/OK|ok|verified/i)
    for (const [id, entry] of shared.entries) {
      const text = read.files.get(id)!
      expect(text, id).toContain(`# ${entry.title}`)
      expect(text, id).toContain(entry.content)
    }
    expect(read.files.get('j-text')).toContain('A calm typed entry.')
    expect(read.files.get('j-text')).toContain('1. What made the morning calm?')
    expect(read.files.get('j-text')).toContain('What is on your mind?')
    for (const [id, chat] of shared.chats) {
      const text = read.files.get(id)!
      expect(text, id).toContain(`# ${chat.title}`)
      let at = 0
      for (const m of chat.messages) {
        const found = text.indexOf(m.text, at)
        expect(found, `${id}: "${m.text}" in order`).toBeGreaterThanOrEqual(at)
        at = found + m.text.length
      }
    }
    expect(read.files.get('c-long')).toContain('snippet A for 1')
    expect(read.files.get('profile')).toContain('I test journals for a living.')
    expect(read.files.get('preferences')).toContain('What did you notice today?')
    expect(read.files.get('fact-2')).toContain('The user likes thing 2.')
    for (const [ref, plain] of shared.media) {
      expect(new Uint8Array(await readFile(join(read.dir, 'media', ...ref.split('/')))), ref).toEqual(plain)
    }

    const c = shared.counts
    const documents = 1 + c.entry + c.conversation + c.message + c.report + c.memory + c.state
    const r = report.firestoreReads
    expect(r.copy).toBeGreaterThanOrEqual(documents)
    expect(r.copy).toBeLessThanOrEqual(documents + 12)
    expect(r.probes).toBe(10)
    // After the fence: user doc, chat docs, a count per chat, state docs, 6 counts. No message is read again.
    expect(r.delta).toBeLessThanOrEqual(1 + 2 * c.conversation + c.state + 6 + 8)
    console.log(`full migration: source ${JSON.stringify(report.source)}, vault ${JSON.stringify(report.vault)}, ` +
      `revision ${report.vaultRevision}, reads ${r.thisRun} (probes ${r.probes}, copy ${r.copy}, delta ${r.delta}), ` +
      `objects written ${h.store.written.length}, media HEADs ${h.store.heads}, export files ${read.files.size}`)
  })

  it('an account the server does not allow is refused before anything is read or written', async () => {
    const h = await harness(shared, undefined, { allowed: false })
    await expect(createMigrator(h.deps()).migrate()).rejects.toBeInstanceOf(MigrationNotAllowed)
    expect(h.store.written).toEqual([])
    expect(h.events).toEqual([])
    expect((await h.server.account()).backend).toBe('firestore')
  })

  it('a checkpoint for an unknown run tells an allowed account from a refused one and changes nothing', async () => {
    // The web screen uses this to decide whether to show itself.
    const probe = { action: 'checkpoint' as const, runId: crypto.randomUUID(), checkpoint: {} }
    const allowed = await harness(shared)
    const yes = await allowed.server.api.migration(probe).catch((err: unknown) => err)
    expect(yes).toBeInstanceOf(MigrationApiError)
    expect([(yes as MigrationApiError).status, (yes as MigrationApiError).code]).toEqual([404, 'migration_run_not_found'])
    expect(await allowed.server.run(probe.runId)).toBeNull()
    expect((await allowed.server.account()).backend).toBe('firestore')
    expect(allowed.server.fenceLog).toEqual([])

    const refused = await harness(shared, undefined, { allowed: false })
    const no = await refused.server.api.migration(probe).catch((err: unknown) => err)
    expect([(no as MigrationApiError).status, (no as MigrationApiError).code]).toEqual([403, 'migration_not_allowed'])
  })

  it('killed at each checkpoint and resumed: same vault, no duplicate messages', async () => {
    // Count the points a restart continues from.
    const probe = await harness(shared)
    expect((await createMigrator(probe.deps()).migrate()).outcome).toBe('switched')
    const points = probe.events.map((e, i) => ({ e, i })).filter(({ e }) => e.step === 'checkpoint' || ['verified', 'fenced', 'delta-committed', 'counts-recorded'].includes(e.step))
    expect(points.length).toBeGreaterThan(8)

    let resumedWithFewerReads = 0
    for (let k = 0; k < points.length; k++) {
      const h = await harness(shared)
      const stop = new AbortController()
      let seen = 0
      const first = await createMigrator(
        h.deps({
          signal: stop.signal,
          onProgress: (event) => {
            if (event.step === 'checkpoint' || ['verified', 'fenced', 'delta-committed', 'counts-recorded'].includes(event.step)) {
              if (seen++ === k) stop.abort()
            }
          },
        }),
      ).migrate()
      expect(first.outcome, `kill ${k}`).toBe('aborted')
      expect(h.server.calls).not.toContain('fail')
      expect(h.server.calls).not.toContain('rollback')

      const second = await createMigrator(h.deps()).migrate()
      expect(second.blockers, `resume ${k}`).toEqual([])
      expect(second.outcome, `resume ${k}: ${second.error}`).toBe('switched')
      expect(second.vault).toEqual(shared.counts)
      await expectNoDuplicates(h)
      expect((await h.server.account()).backend).toBe('vault')
      if (second.firestoreReads.copy < first.firestoreReads.copy || k > 3) resumedWithFewerReads++
    }
    expect(resumedWithFewerReads).toBeGreaterThan(0)
    console.log(`kill and resume: ${points.length} kill points, every resume switched with ${shared.counts.message} messages and no duplicate`)
  })

  it('a crash between objects, pointer and catalog, and a lost local checkpoint, all resume cleanly', async () => {
    const cases: { name: string; arm: (h: Harness) => void }[] = [
      {
        name: 'manifest stored, pointer not',
        arm: (h) => {
          let pointerPuts = 0
          h.store.beforePut = (key) => {
            if (key === 'vault/current' && ++pointerPuts === 3) throw new Error('killed before the pointer')
          }
        },
      },
      {
        name: 'pointer stored, catalog commit never sent',
        arm: (h) => {
          h.server.before = (call, body) => {
            if (call === 'revisions' && (body as { revision: number }).revision === 3) throw new Error('killed before the catalog commit')
          }
        },
      },
      {
        name: 'catalog commit applied, response lost',
        arm: (h) => {
          let n = 0
          h.server.after = (call) => {
            if (call === 'revisions' && ++n === 3) throw new Error('response lost')
          }
        },
      },
    ]
    for (const lost of [false, true]) {
      for (const { name, arm } of cases) {
        const h = await harness(shared)
        arm(h)
        const first = await createMigrator(h.deps()).migrate()
        // An error (not a stop) before the fence fails the run and leaves the account alone.
        expect(first.outcome, name).toBe('failed')
        await expectOnFirestore(h, 'failed')
        h.store.beforePut = null
        h.server.before = null
        h.server.after = null
        if (lost) await h.checkpoints.clear(shared.uid)

        // A failed run is finished. A new run reuses the stored vault.
        const again = await harness(shared)
        const store = again.server.gate(h.objects, again.runId)
        // Same catalog as before: the account keeps its vault ID and head.
        const retry = createMigrator({ ...h.deps(), runId: again.runId, store: h.server.gate(h.objects, again.runId) })
        void store
        const second = await retry.migrate()
        expect(second.blockers, name).toEqual([])
        expect(second.outcome, `${name}: ${second.error}`).toBe('switched')
        expect(second.vault).toEqual(shared.counts)
        await expectNoDuplicates(h)
      }
    }
  })

  it('writes made during the copy are picked up by the final delta', async () => {
    const seed = await seedInto(undefined)
    const backend = sources.get(seed)!
    const h = await harness(seed)
    const uid = seed.uid
    const late = T0 + 5_000
    let done = false
    const duringCopy = async (event: ProgressEvent): Promise<void> => {
      // Journals and chats are behind the copy by now.
      if (done || event.phase !== 'copy' || event.collection !== 'dailyReports') return
      done = true
      const enc = (text: string, aad: string) => sealedFor(seed.dek, text, aad)
      await backend.set('journals', 'j-late', {
        userId: uid, type: 'text', title: await enc('Written during the copy', 'journals.title'),
        content: await enc('This entry did not exist when the copy began.', 'journals.content'),
        createdAt: ts(late), updatedAt: ts(late), media: [],
      })
      const edited = seed.docs.find((d) => d.path === 'journals' && d.id === 'j-extra-00')!
      await backend.set('journals', 'j-extra-00', {
        ...edited.data, content: await enc('Edited during the copy.', 'journals.content'), updatedAt: ts(late),
      })
      await backend.remove('journals', 'j-extra-01')
      const longChat = seed.docs.find((d) => d.path === 'chats' && d.id === 'c-long')!
      await backend.set('chats/c-long/messages', 'zz-late-1', {
        role: 'user', text: await enc('One more thing, said during the copy.', 'messages.text'), createdAt: ts(late),
      })
      await backend.set('chats/c-long/messages', 'aa-late-2', {
        role: 'assistant', text: await enc('Noted, during the copy.', 'messages.text'), createdAt: ts(late + 1000),
      })
      await backend.set('chats', 'c-long', { ...longChat.data, lastMessageAt: ts(late + 1000) })
      await backend.set('chats', 'c-late', {
        userId: uid, kind: 'text', title: await enc('A chat started during the copy', 'chats.title'),
        createdAt: ts(late), lastMessageAt: ts(late + 500),
      })
      await backend.set('chats/c-late/messages', 'l1', { role: 'user', text: await enc('Hello from the delta.', 'messages.text'), createdAt: ts(late + 500) })
      await backend.set(`userFacts/${uid}/facts`, 'fact-late', {
        category: await enc('preference', 'userFacts.category'), subject: await enc('Late', 'userFacts.subject'),
        statement: await enc('Learned during the copy.', 'userFacts.statement'),
        status: 'active', createdAt: ts(late), updatedAt: ts(late),
      })
    }
    const report = await createMigrator(h.deps({ onProgress: duringCopy })).migrate()
    expect(done).toBe(true)
    expect(report.blockers).toEqual([])
    expect(report.outcome, report.error).toBe('switched')

    const expected = { ...seed.counts, conversation: seed.counts.conversation + 1, message: seed.counts.message + 3, memory: seed.counts.memory + 1 }
    expect(report.source).toEqual(expected)
    expect(report.vault).toEqual(expected)
    expect(report.delta.recordsWritten).toBeGreaterThanOrEqual(6)
    expect(report.delta.tombstones).toBe(1)

    const snapshot = await readVault(h.objects, seed.dek)
    expect(countVault(snapshot.state)).toEqual(expected)
    expect(tombstones(snapshot.state).map((t) => t.id)).toEqual(['j-extra-01'])
    const tail = conversationMessages(snapshot.state, 'c-long').slice(-2).map((m) => m.id)
    expect(tail).toEqual(['zz-late-1', 'aa-late-2'])
    const read = await standalone(h.objects)
    expect(read.files.get('j-late')).toContain('This entry did not exist when the copy began.')
    expect(read.files.get('j-extra-00')).toContain('Edited during the copy.')
    expect(read.files.has('j-extra-01')).toBe(false)
    expect(read.files.get('c-long')).toContain('One more thing, said during the copy.')
    expect(read.files.get('c-late')).toContain('Hello from the delta.')
    expect(read.files.get('fact-late')).toContain('Learned during the copy.')
    // The delta commits were let through the fence because they name the run.
    const fenceAt = h.server.calls.indexOf('fence')
    expect(h.server.calls.slice(fenceAt).some((c) => c.startsWith('revisions'))).toBe(true)
    console.log(`delta: ${report.delta.recordsWritten} records and ${report.delta.tombstones} tombstone after the fence, ` +
      `delta reads ${report.firestoreReads.delta}, strategy ${JSON.stringify(report.delta.strategy)}`)
  })

  it('a failed verification leaves the account on Firestore', async () => {
    // Before the fence: a media object that does not answer HEAD.
    const h = await harness(shared)
    const head = h.store.head.bind(h.store)
    h.store.head = async (key) => (key === 'journals/j-image/image-4444.jpg' ? null : head(key))
    const report = await createMigrator(h.deps()).migrate()
    expect(report.outcome).toBe('blocked')
    expect(codes(report)).toEqual(['missing_media'])
    expect(report.media.missing).toEqual(['journals/j-image/image-4444.jpg'])
    await expectOnFirestore(h, 'failed')
    expect(h.server.calls).not.toContain('fence')
    expect(h.server.fenceLog).not.toContain('vault')

    // After the fence: an entry written during the copy names a media object that
    // is not in storage. The second verification finds it, and the run is rolled back.
    const lateSeed = await seedInto(undefined, newUid(), { extraEntries: 0, bigChatMessages: 3 })
    const lateSource = sources.get(lateSeed)!
    const g = await harness(lateSeed)
    let wrote = false
    const after = await createMigrator(
      g.deps({
        onProgress: async (event) => {
          if (wrote || event.collection !== 'chats') return
          wrote = true
          const base = lateSeed.docs.find((d) => d.path === 'journals' && d.id === 'j-image')!
          await lateSource.set('journals', 'j-late-image', {
            ...base.data,
            media: [{ s3Key: `users/${lateSeed.uid}/journals/j-late-image/image-9999.jpg`, kind: 'image' }],
            updatedAt: ts(T0 + 3000),
          })
        },
      }),
    ).migrate()
    expect(after.outcome).toBe('blocked')
    expect(codes(after)).toEqual(['missing_media'])
    expect(g.server.calls).toContain('fence')
    expect(g.server.calls.at(-1)).toBe('rollback')
    await expectOnFirestore(g, 'rolled_back')
    expect(g.server.fenceLog.at(-1)).toBe('firestore')

    // After the fence: the API refuses the switch because the counts differ.
    const k = await harness(shared)
    k.server.before = (call, body) => {
      const counts = (body as { counts?: { vault: Record<string, number> } }).counts
      if (call === 'counts' && k.server.calls.includes('fence') && counts) counts.vault.entry = (counts.vault.entry ?? 0) - 1
    }
    const refused = await createMigrator(k.deps()).migrate()
    expect(refused.outcome).toBe('failed')
    expect(k.server.calls).toContain('fence')
    expect(k.server.calls.at(-1)).toBe('rollback')
    expect(k.server.fenceLog.length).toBeGreaterThanOrEqual(2)
    expect(k.server.fenceLog.at(-1)).toBe('firestore')
    const account = await k.server.account()
    expect(account.backend).toBe('firestore')
    expect(account.writesPaused ?? false).toBe(false)
    expect((await k.server.run(k.runId))?.state).toBe('rolled_back')
    console.log(`failed verify: before the fence run state failed, after the fence run state rolled_back, journalStore values ${JSON.stringify(k.server.fenceLog)}`)
  })

  it('rollback works until the first vault write, then the API demands a reconcile', async () => {
    const h = await harness(shared)
    const migrator = createMigrator(h.deps())
    expect((await migrator.migrate()).outcome).toBe('switched')
    expect((await h.server.account()).backend).toBe('vault')

    const status = await migrator.rollback()
    expect(status.backend).toBe('firestore')
    expect(status.runState).toBe('rolled_back')
    expect(h.server.fenceLog.at(-1)).toBe('firestore')
    expect((await h.server.account()).writesPaused ?? false).toBe(false)

    // A second account switches, a client then writes to the vault, and the rollback is refused.
    const g = await harness(shared)
    const second = createMigrator(g.deps())
    expect((await second.migrate()).outcome).toBe('switched')
    const base = await readVault(g.objects, shared.dek)
    const operationId = crypto.randomUUID()
    const { rev: _rev, ...rest } = liveRecords(base.state).find((r) => r.id === 'profile')!
    const again = rest as RecordDraft
    const written = await commit(g.objects, shared.dek, base, {
      records: [again], operationId, deviceId: 'test-device', committedAtMs: T0 + 9_000_000,
    })
    if (written.status !== 'committed') throw new Error('test commit did not apply')
    await g.server.catalog.commitRevision(
      shared.uid,
      g.server.p5.parseCommit(
        {
          operationId, storageGeneration: 1, expectedPredecessor: base.revision, revision: written.snapshot.revision,
          manifestKey: written.snapshot.pointer!.manifestKey, manifestSha256: written.snapshot.pointer!.manifestSha256,
          delta: [catalogDeltaFor(liveRecords(written.snapshot.state).find((r) => r.id === 'profile')!, written.snapshot.manifest!.segments.at(-1)!.key)],
        },
        { 'x-argo-vault-format': '1', 'x-argo-device-id': 'test-device' },
      ),
    )
    const refusal = await second.rollback().catch((err: unknown) => err)
    expect(refusal).toBeInstanceOf(MigrationApiError)
    expect((refusal as MigrationApiError).code).toBe('reconcile_required')
    expect((await g.server.account()).backend).toBe('vault')
  })

  it('a document that cannot be decoded or decrypted is quarantined and blocks the switch', async () => {
    const seed = await seedInto(undefined, newUid(), { extraEntries: 1, bigChatMessages: 4 })
    const backend = sources.get(seed)!
    const good = seed.docs.find((d) => d.path === 'journals' && d.id === 'j-text')!
    const content = good.data.content as { ct: string }
    const flipped = (content.ct[0] === 'A' ? 'B' : 'A') + content.ct.slice(1)
    await backend.set('journals', 'j-bad-ciphertext', { ...good.data, content: { ...content, ct: flipped } })
    await backend.set('journals', 'j-bad-shape', { ...good.data, createdAt: 'yesterday' })
    await backend.set('chats/c-entry/messages', 'm-bad', { role: 'user', text: { v: 1, alg: 'A256GCM', iv: 'AAAA', ct: 'AAAA', tag: 'AAAA' }, createdAt: ts(T0 - 1000) })
    await backend.set('journals', 'j-bad-key', {
      ...good.data, media: [{ s3Key: `users/${seed.uid}/journals/j-bad-key/my photo.jpg`, kind: 'image' }],
    })
    await backend.set('journals', 'j-foreign-key', {
      ...good.data, media: [{ s3Key: 'users/someone-else/journals/x/image-1.jpg', kind: 'image' }],
    })

    const dry = await createMigrator((await harness(seed)).deps()).dryRun()
    expect(codes(dry)).toEqual(['quarantine', 'refused_media_key'])
    expect(dry.quarantine.map((q) => q.id).sort()).toEqual(['j-bad-ciphertext', 'j-bad-shape', 'm-bad'])
    expect(dry.refusedMedia.map((r) => `${r.id}:${r.reason}`).sort()).toEqual(['j-bad-key:shape_refused', 'j-foreign-key:outside_account'])

    const h = await harness(seed)
    const report = await createMigrator(h.deps()).migrate()
    expect(report.outcome).toBe('blocked')
    expect(codes(report)).toContain('quarantine')
    expect(codes(report)).toContain('refused_media_key')
    expect(report.quarantine).toHaveLength(3)
    await expectOnFirestore(h, 'failed')
    expect(h.server.calls).not.toContain('fence')
    console.log(`quarantine: ${report.quarantine.map((q) => `${q.id} (${q.reason})`).join(', ')}; refused keys: ${report.refusedMedia.map((r) => `${r.id} (${r.reason})`).join(', ')}`)
  })

  it('old call recordings, first-version encouragements, a pending upload and tolerated missing media do not block a switch', async () => {
    const seed = await seedInto(undefined, newUid(), { extraEntries: 1, bigChatMessages: 4 })
    const backend = sources.get(seed)!
    const chat = seed.docs.find((d) => d.path === 'chats')!
    const legacyKey = `voice/${seed.uid}/11111111-2222-3333-4444-555555555555.wav`
    await backend.set('chats', 'c-old-call', {
      userId: seed.uid, kind: 'voice', createdAt: chat.data.createdAt, vapiCallId: 'call-old', recordingPath: legacyKey,
    })
    await backend.set('chats', 'c-uploading', {
      userId: seed.uid, kind: 'voice', createdAt: chat.data.createdAt,
      uploadingRecordingKeys: [`users/${seed.uid}/voice/late.m4a`],
    })
    await backend.set(`dailyEncouragements/${seed.uid}/messages`, 'old-shape', {
      title: await sealedFor(seed.dek, 'Old title', 'dailyEncouragements.title'),
      body: await sealedFor(seed.dek, 'Old body', 'dailyEncouragements.body'),
      createdAt: ts(T0 - 5000), deliveredAt: ts(T0 - 4000),
    })
    const missing = 'journals/j-image/image-4444.jpg'
    const gone = async (h: Harness): Promise<Harness> => {
      const head = h.store.head.bind(h.store)
      h.store.head = async (key) => (key === missing ? null : head(key))
      return h
    }

    // With the defaults the pending upload and the missing object still block.
    const strict = await createMigrator((await gone(await harness(seed))).deps()).dryRun()
    expect(codes(strict)).toEqual(['missing_media', 'pending_recording'])

    const h = await gone(await harness(seed))
    const report = await createMigrator(h.deps({}, { allowPendingRecordings: true, maxMissingMedia: 1 })).migrate()
    expect(report.blockers).toEqual([])
    expect(report.outcome).toBe('switched')
    expect(report.quarantine).toEqual([])
    expect(report.refusedMedia).toEqual([])
    expect(report.pendingRecordings).toEqual(['c-uploading'])
    expect(report.media.missing).toEqual([missing])
    expect(report.vault).toEqual(report.source)

    const state = (await readVault(h.objects, seed.dek)).state
    const live = new Map(liveRecords(state).map((r) => [r.id, r as unknown as Record<string, any>]))
    const old = live.get('c-old-call')!
    expect(old.meta.legacyRecordingKey).toBe(legacyKey)
    expect(old.sessions).toEqual([{ sessionId: 'call-old', mode: 'voice', startedAtMs: expect.any(Number), recording: null }])
    const note = live.get('report:encouragement:old-shape')!
    expect(Object.keys(note.fields).sort()).toEqual(['body', 'title'])
    expect(await openField(seed.dek, note.fields.body.env, 'dailyEncouragements.body')).toBe('Old body')
  })

  it('graph candidates, owner decisions and the info archive do not block a switch and are reported as left on Firebase', async () => {
    const seed = await seedInto(undefined, newUid(), { extraEntries: 0, bigChatMessages: 3 })
    const backend = sources.get(seed)!
    await backend.set('personaChats_dev', `pc-${seed.uid}`, { userId: seed.uid, personaId: 'p1', createdAt: ts(T0 - 5000) })
    await backend.set(`userFacts/${seed.uid}/graphCandidates`, 'g1', { status: 'pending' })
    await backend.set(`userFacts/${seed.uid}/graphCandidates`, 'g2', { status: 'pending' })
    await backend.set(`userFacts/${seed.uid}/graphCandidateTombstones`, 't1', { payload: 'x' })
    await backend.set(`userFacts/${seed.uid}/graphOwnerMentionDecisions`, 'd1', { payload: 'x' })
    await backend.set(`userFacts/${seed.uid}/graphOwnerRelationDecisions`, 'd2', { payload: 'x' })
    await backend.set(`userFacts/${seed.uid}/graphOwnerIdentities`, 'o1', { payload: 'x' })
    await backend.set(`userFacts/${seed.uid}/graphOwnerRelationships`, 'o2', { payload: 'x' })
    await backend.set(`userFacts/${seed.uid}/graphOwnerNotes`, 'o3', { payload: 'x' })
    await backend.set(`users/${seed.uid}/infoArchive`, 'a1', { kind: 'note' })
    await backend.set(`userFacts/${seed.uid}/graphSourceRegistry`, 's1', { generation: 1 })

    // The dry run names no blocker either.
    const dry = await createMigrator((await harness(seed)).deps()).dryRun()
    expect(dry.outcome).toBe('dry-run')
    expect(dry.blockers).toEqual([])

    const h = await harness(seed)
    // No option acknowledges anything: there is nothing to acknowledge.
    const report = await createMigrator(h.deps()).migrate()
    expect(report.outcome).toBe('switched')
    expect(report.blockers).toEqual([])
    expect(h.server.calls).toContain('fence')
    expect((await h.server.account()).backend).toBe('vault')
    const counted = Object.fromEntries(report.unmapped.map((u) => [u.id, u.count]))
    expect(counted).toEqual({
      personaChats: 1, personaMemories: null,
      graphCandidates: 2, graphCandidateTombstones: 1, graphOwnerMentionDecisions: 1, graphOwnerRelationDecisions: 1,
      graphOwnerIdentities: 1, graphOwnerRelationships: 1, graphOwnerNotes: 1, infoArchive: 1, graphSourceRegistry: 1,
    })
    const left = report.unmapped.filter((u) => u.leftOnFirebase)
    expect(left.map((u) => u.id)).toEqual(['personaChats', 'personaMemories', ...LEFT_GRAPH_IDS])
    for (const item of left) {
      expect(item.blocksSwitch).toBe(false)
      expect(item.note).toMatch(/^Left on Firebase, not migrated\./)
    }
    // None of it was copied: the vault holds only the mapped record types.
    expect(report.vault).toEqual(report.source)
    // The source is only read: the documents are still there.
    expect(await backend.reader(seed.uid).count({ path: `userFacts/${seed.uid}/graphCandidates` })).toBe(2)
    expect(await backend.reader(seed.uid).count({ path: `users/${seed.uid}/infoArchive` })).toBe(1)
    console.log(`left on Firebase: ${left.map((u) => `${u.id}=${u.count}`).join(', ')}`)
  })

  it('persona conversations and memories do not block a switch and are reported as left on Firebase', async () => {
    const seed = await seedInto(undefined, newUid(), { extraEntries: 0, bigChatMessages: 3 })
    const backend = sources.get(seed)!
    await backend.set('personaChats_dev', `pc1-${seed.uid}`, { userId: seed.uid, personaId: 'p1', createdAt: ts(T0 - 5000) })
    await backend.set('personaChats_dev', `pc2-${seed.uid}`, { userId: seed.uid, personaId: 'p2', createdAt: ts(T0 - 4000) })
    await backend.set(`personaMemories/${seed.uid}/personas/p1/memories`, 'm1', { text: 'x' })

    const h = await harness(seed)
    // No option acknowledges anything: there is nothing to acknowledge.
    const report = await createMigrator(h.deps()).migrate()
    expect(report.outcome).toBe('switched')
    expect(report.blockers).toEqual([])
    const left = report.unmapped.filter((u) => u.leftOnFirebase)
    expect(left.map((u) => [u.id, u.count, u.blocksSwitch])).toEqual([
      ['personaChats', 2, false],
      ['personaMemories', null, false],
      ...LEFT_GRAPH_IDS.map((id) => [id, 0, false]),
    ])
    for (const item of left) expect(item.note).toMatch(/^Left on Firebase, not migrated\./)
    // No collection blocks a switch. The only one not left behind is replaced by the catalog.
    expect(report.unmapped.filter((u) => u.blocksSwitch)).toEqual([])
    expect(report.unmapped.filter((u) => !u.leftOnFirebase).map((u) => u.id)).toEqual(['graphSourceRegistry'])
    // The source is only read: the persona documents are still there.
    const persona = { path: 'personaChats_dev', filters: [{ field: 'userId', op: '==' as const, value: seed.uid }] }
    expect(await backend.reader(seed.uid).count(persona)).toBe(2)
  })

  it('declining the confirmation stops before the fence', async () => {
    const h = await harness(shared)
    const report = await createMigrator(h.deps({}, { confirmFence: async () => false })).migrate()
    expect(report.outcome).toBe('cancelled')
    expect(h.server.calls).not.toContain('fence')
    expect((await h.server.account()).backend).toBe('firestore')
    // The same run continues later without copying again.
    const copyReads = report.firestoreReads.copy
    const resumed = await createMigrator(h.deps()).migrate()
    expect(resumed.outcome).toBe('switched')
    expect(resumed.firestoreReads.copy).toBe(0)
    expect(copyReads).toBeGreaterThan(0)
  })
})

describe('final delta without the journals(userId, updatedAt) index (in-memory reader)', () => {
  it('reads journals again and still finds the change', async () => {
    const source = new MemorySource()
    source.journalsIndexMissing = true
    const seed = await seedInto(source)
    const h = await harness(seed, source)
    const dry = await createMigrator(h.deps()).dryRun()
    expect(dry.delta.journalsIndexAvailable).toBe(false)

    let done = false
    const report = await createMigrator(
      h.deps({
        onProgress: async (event) => {
          if (done || event.collection !== 'chats') return
          done = true
          const edited = seed.docs.find((d) => d.path === 'journals' && d.id === 'j-extra-02')!
          await source.set('journals', 'j-extra-02', {
            ...edited.data, title: await sealedFor(seed.dek, 'Retitled during the copy', 'journals.title'), updatedAt: ts(T0 + 4000),
          })
        },
      }),
    ).migrate()
    expect(report.outcome, report.error).toBe('switched')
    expect(report.delta.journalsIndexAvailable).toBe(false)
    expect(report.delta.strategy.journals).toBe('rescan')
    // The retitled entry, plus j-text: its legacy plaintext prompt is sealed with a fresh IV on every read.
    expect(report.delta.recordsWritten).toBe(2)
    expect(report.firestoreReads.delta).toBeGreaterThanOrEqual(seed.counts.entry)
    expect((await standalone(h.objects)).files.get('j-extra-02')).toContain('# Retitled during the copy')
  })

  it('the dry run probe and the delta ask the same journals query, and firestore.indexes.json declares its index', async () => {
    const source = new MemorySource()
    const seed = await seedInto(source)
    const h = await harness(seed, source)
    const asked: SourcePageQuery[] = []
    const recording = (): FirestoreReader => {
      const inner = source.reader()
      return {
        ...inner,
        getPage: (query) => {
          if (query.path === 'journals' && query.orderBy !== undefined && query.orderBy !== DOCUMENT_ID) asked.push(query)
          return inner.getPage(query)
        },
      }
    }
    const dry = await createMigrator(h.deps({ reader: recording() })).dryRun()
    expect(dry.delta.journalsIndexAvailable).toBe(true)
    const probes = asked.length
    expect(probes).toBe(1)
    const report = await createMigrator(h.deps({ reader: recording() })).migrate()
    expect(report.outcome, report.error).toBe('switched')
    expect(report.delta.strategy.journals).toBe('narrow')
    expect(asked.length).toBeGreaterThan(probes)

    // The index a query needs: its equality fields, then the field it orders by, in that direction.
    // The reader orders ascending, with the document ID as the tie-break Firestore adds by itself.
    const shapes = new Set(
      asked.map((query) => {
        const filters = query.filters ?? []
        const equal = filters.filter((f) => f.op === '==').map((f) => `${f.field} ASCENDING`)
        expect(filters.filter((f) => f.op !== '==').map((f) => f.field)).toEqual([query.orderBy])
        return [...equal, `${query.orderBy} ASCENDING`].join(', ')
      }),
    )
    expect([...shapes]).toEqual(['userId ASCENDING, updatedAt ASCENDING'])

    const declared = JSON.parse(await readFile(new URL('../../../firestore.indexes.json', import.meta.url), 'utf8')) as {
      indexes: { collectionGroup: string; queryScope: string; fields: { fieldPath: string; order?: string }[] }[]
    }
    const journals = declared.indexes
      .filter((index) => index.collectionGroup === 'journals' && index.queryScope === 'COLLECTION')
      .map((index) => index.fields.map((f) => `${f.fieldPath} ${f.order}`).join(', '))
    expect(journals).toContain([...shapes][0])
  })
})
