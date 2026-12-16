// The migrator: copy one account's journal content from Firestore into a vault,
// verify the copy, fence old writers, copy what changed meanwhile, verify again
// and switch the account.
//
// It runs in an unlocked client because only the client holds the data key.
// Everything it touches is passed in: a read-only Firestore view, an object
// store, the migration API, a clock and the key. It has no Firestore write and
// no delete of any kind. The only object writes are new vault objects.
//
// Order of a run, and what each failure does:
//
//   start                         403: the account is not allowed, nothing happened
//   count unmapped collections    never a failure. Persona data, graph candidates and owner
//                                 decisions and the info archive are not copied: they are
//                                 reported as left on Firebase, with a count where a
//                                 client can count them, and need no confirmation.
//   copy in bounded pages         one vault revision per 200 records, catalog commit and
//                                 checkpoint after each; any error: fail
//   verify                        any finding: fail
//   confirm, then fence           old clients can no longer write
//   final delta                   commits name the run so they pass the fence
//   verify again, record counts   any finding or error after the fence: rollback
//   switch
//
// `fail` and `rollback` both leave the account on Firestore. A stop through the
// abort signal calls neither: the run stays where it is and the next call with
// the same run ID continues from the last checkpoint.
//
// Restart safety. A document always maps to the same record ID, and a
// conversation's messages are cut into batches by a rule that depends only on
// the ordered messages. Writing a page twice therefore replaces records with
// equal ones. Nothing is ever appended, so a restart cannot duplicate a message.

import {
  allMediaRefs,
  commit,
  createVault,
  HEADER_KEY,
  isConversation,
  isEntry,
  isGeneric,
  isMessages,
  isTombstone,
  liveRecords,
  manifestKey,
  MANIFEST_PREFIX,
  mediaRefs,
  MissingObjectError,
  openEntry,
  openFields,
  openGeneric,
  openMessage,
  openSegment,
  parseHeader,
  readVault,
  sha256Hex,
  utf8,
  verifyVault,
  type Message,
  type ObjectStore,
  type RandomSource,
  type RecordDraft,
  type VaultRecord,
  type VaultSnapshot,
  type VaultState,
  type WrappedKeyEnvelope,
} from '../../argo-vault/src/index.ts'
import { isNotAllowed, MigrationApiError, type MigrationApi, type MigrationStatus } from './api.ts'
import {
  collectionFor,
  DELTA_RULES,
  MAPPING_TABLE,
  UNMAPPED_COLLECTIONS,
  type CollectionKey,
} from './inventory.ts'
import {
  batchMessages,
  catalogDeltaFor,
  DAILY_REPORT,
  ENCOURAGEMENT,
  FACT_STATE,
  mapChat,
  mapGeneric,
  mapJournal,
  mapMessage,
  mapUser,
  MIRROR_INPUTS,
  newMapStats,
  orderMessages,
  recordBytes,
  RefusedMediaKey,
  Unmappable,
  USER_FACT,
  type CatalogDeltaItem,
  type ConversationDraft,
  type GenericSpec,
  type MapContext,
  type MappedUser,
  type MapStats,
  type OrderedMessage,
} from './mapping.ts'
import {
  emptyCounts,
  READ_FORMULA,
  sameCounts,
  type Blocker,
  type BlockerCode,
  type Counts,
  type MigrationReport,
  type Outcome,
  type QuarantineItem,
  type RefusedMediaItem,
  type UnmappedResult,
} from './report.ts'
import {
  CountingReader,
  DOCUMENT_ID,
  MissingIndexError,
  readsForCount,
  type FirestoreReader,
  type SourceCollection,
  type SourceDoc,
  type SourcePageQuery,
} from './source.ts'

// ---------------------------------------------------------------- dependencies

/** The object store, plus a HEAD that proves an object exists without fetching it. */
export interface MigrationObjectStore extends ObjectStore {
  head(key: string): Promise<{ bytes: number | null } | null>
}

/** Give a plain ObjectStore a `head`. Meant for in-memory and directory stores: it reads the object. */
export function withHead(store: ObjectStore): MigrationObjectStore {
  return {
    get: (key) => store.get(key),
    put: (key, bytes, condition) => store.put(key, bytes, condition),
    list: (prefix) => store.list(prefix),
    head: async (key) => {
      const found = await store.get(key)
      return found ? { bytes: found.bytes.length } : null
    },
  }
}

export interface MigrationCheckpoint {
  v: 1
  vaultId: string
  /** When the copy began. The final delta looks for changes after this, minus the lookback. */
  copyStartedAtMs: number
  phase: 'copy' | 'copied'
  /** Vault revision that held everything this checkpoint describes. */
  revision: number
  done: Partial<Record<CollectionKey, true>>
  /** Last document ID of each collection whose records are committed. */
  cursors: Partial<Record<CollectionKey, string>>
  source: Counts
  quarantine: QuarantineItem[]
  refusedMedia: RefusedMediaItem[]
  pendingRecordings: string[]
  unclassifiedUserFields: string[]
  hasRecoverySlot: boolean | null
  stats: MapStats
  recordsPlaintextBytes: number
  /** Firestore reads so far, across interrupted attempts. */
  reads: number
}

/**
 * Durable progress on this device. The API also receives every checkpoint, but
 * it does not hand it back, so a restart on the same device reads it from here.
 * Without it a restart copies from the beginning, which costs reads and writes
 * equal records again, never duplicates.
 */
export interface CheckpointStore {
  load(uid: string): Promise<MigrationCheckpoint | null>
  save(uid: string, checkpoint: MigrationCheckpoint): Promise<void>
  clear(uid: string): Promise<void>
}

export class MemoryCheckpointStore implements CheckpointStore {
  private readonly held = new Map<string, string>()
  async load(uid: string): Promise<MigrationCheckpoint | null> {
    const raw = this.held.get(uid)
    return raw ? (JSON.parse(raw) as MigrationCheckpoint) : null
  }
  async save(uid: string, checkpoint: MigrationCheckpoint): Promise<void> {
    this.held.set(uid, JSON.stringify(checkpoint))
  }
  async clear(uid: string): Promise<void> {
    this.held.delete(uid)
  }
}

export interface ProgressEvent {
  phase: 'start' | 'probe' | 'copy' | 'verify' | 'fence' | 'delta' | 'counts' | 'switch'
  /** A stable name. `checkpoint` marks every point a restart continues from. */
  step: string
  collection?: CollectionKey
  revision?: number
  reads: number
  source: Counts
}

export interface MigratorOptions {
  /** Documents per Firestore page. Default 200. */
  pageSize?: number
  /** Records per vault revision. Default 200, the API accepts 500 catalog rows per commit. */
  recordsPerCommit?: number
  /** Open every envelope of every Nth document while copying. Default 1: every document. */
  verifyDecryptEvery?: number
  /** Records opened again from the finished vault in each verification. Default 60. */
  sampleSize?: number
  /** How far before the copy start the delta looks, to cover device clocks that run behind. Default 48 hours. */
  deltaLookbackMs?: number
  /** Refuse to migrate an account whose key slots hold no recovery slot. Default true. */
  requireRecoverySlot?: boolean
  /**
   * Migrate while a call recording is still uploading. Safe only when the client
   * writes a late recording to the vault after the switch. Default false.
   */
  allowPendingRecordings?: boolean
  /** How many referenced media objects may be absent from storage before the run is blocked. Default 0. */
  maxMissingMedia?: number
  /** HEAD every media reference during a dry run, to report missing objects and total size. Default true. */
  dryRunHeadMedia?: boolean
  /** Parallel HEAD requests. Default 6. */
  headConcurrency?: number
  /** Asked once, before the fence. Answer false to stop without fencing. Default: proceed. */
  confirmFence?: (summary: { source: Counts; vault: Counts; reads: number }) => Promise<boolean>
  storageKind?: 'argo_s3' | 'user_s3'
}

export interface MigratorDeps {
  uid: string
  reader: FirestoreReader
  store: MigrationObjectStore
  api: MigrationApi
  dek: CryptoKey
  now: () => number
  /** UUID of this migration run. Reuse it to continue an interrupted run. */
  runId: string
  deviceId: string
  checkpoints?: CheckpointStore
  options?: MigratorOptions
  onProgress?: (event: ProgressEvent) => void | Promise<void>
  /** Stops the run at the next step without failing it, so it can be continued. */
  signal?: AbortSignal
  rng?: RandomSource
}

/** The run was stopped through the abort signal. Nothing was failed or rolled back. */
export class MigrationAborted extends Error {
  constructor() {
    super('The migration was stopped and can be continued')
    this.name = 'MigrationAborted'
  }
}

/** The server does not allow this account to migrate. */
export class MigrationNotAllowed extends Error {
  constructor() {
    super('This account is not allowed to migrate')
    this.name = 'MigrationNotAllowed'
  }
}

/** The run is finished (failed, rolled back) and cannot continue. Start again with a new run ID. */
export class MigrationRunFinished extends Error {
  readonly runState: string
  constructor(runState: string) {
    super(`This migration run is ${runState}; start a new run`)
    this.name = 'MigrationRunFinished'
    this.runState = runState
  }
}

class Blocked extends Error {
  readonly blockers: Blocker[]
  constructor(blockers: Blocker[]) {
    super('blocked')
    this.name = 'Blocked'
    this.blockers = blockers
  }
}

// ---------------------------------------------------------------- helpers

/** A UUID-shaped operation ID that depends only on the vault and the revision. */
export async function operationIdFor(vaultId: string, revision: number): Promise<string> {
  const hex = await sha256Hex(utf8(`argo-vault-migrate|${vaultId}|${revision}`))
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-4${hex.slice(13, 16)}-8${hex.slice(17, 20)}-${hex.slice(20, 32)}`
}

/** Live records per type, with messages counted one by one. */
export function countVault(state: VaultState): Counts {
  const counts = emptyCounts()
  for (const record of liveRecords(state)) {
    if (isMessages(record)) counts.message += record.messages.length
    else if (record.t in counts && record.t !== 'message') counts[record.t as keyof Counts]++
  }
  return counts
}

function stripRev(record: VaultRecord | RecordDraft): string {
  const { rev: _rev, ...rest } = record as Record<string, unknown>
  return JSON.stringify(rest)
}

function describeError(err: unknown): string {
  if (err instanceof Error) return `${err.name}: ${err.message}`.slice(0, 400)
  return String(err).slice(0, 400)
}

function dateKey(msValue: number): string {
  return new Date(msValue).toISOString().slice(0, 10)
}

async function pool<T>(items: T[], concurrency: number, work: (item: T) => Promise<void>): Promise<void> {
  let next = 0
  const runner = async (): Promise<void> => {
    while (next < items.length) await work(items[next++]!)
  }
  await Promise.all(Array.from({ length: Math.max(1, Math.min(concurrency, items.length)) }, runner))
}

const GENERIC_COLLECTIONS: { key: Exclude<CollectionKey, 'user' | 'journals' | 'chats'>; spec: GenericSpec; count: keyof Counts }[] = [
  { key: 'dailyReports', spec: DAILY_REPORT, count: 'report' },
  { key: 'encouragements', spec: ENCOURAGEMENT, count: 'report' },
  { key: 'mirrorInputs', spec: MIRROR_INPUTS, count: 'report' },
  { key: 'facts', spec: USER_FACT, count: 'memory' },
  { key: 'factState', spec: FACT_STATE, count: 'state' },
]

interface Sink {
  write(drafts: RecordDraft[]): Promise<void>
  /** A unit a restart can continue after is complete. `mark` records it in the checkpoint. */
  unit(collection: CollectionKey, mark: (cp: MigrationCheckpoint) => void): Promise<void>
}

// ---------------------------------------------------------------- the run

class Run {
  private readonly d: MigratorDeps
  private readonly o: Required<Omit<MigratorOptions, 'confirmFence'>> & Pick<MigratorOptions, 'confirmFence'>
  private readonly reader: CountingReader
  private readonly checkpoints: CheckpointStore
  private readonly mode: 'dry-run' | 'migrate'
  private readonly startedAtMs: number
  private readonly steps: string[] = []
  private cp: MigrationCheckpoint
  private readsBefore = 0
  private readsProbes = 0
  private readsCopy = 0
  private readsDelta = 0
  private vaultId: string | null = null
  private snapshot: VaultSnapshot | null = null
  private user: MappedUser | null = null
  private unmapped: UnmappedResult[] = []
  private blockers: Blocker[] = []
  private documents = 0
  private buffer: RecordDraft[] = []
  private firstCommit = true
  private readonly headCache = new Map<string, number | null>()
  private readonly missingMedia = new Set<string>()
  private readonly dryRefs = new Set<string>()
  private vaultCounts: Counts | null = null
  private delta: MigrationReport['delta'] = {
    ran: false, strategy: {}, recordsWritten: 0, tombstones: 0, journalsIndexAvailable: null,
  }
  private fenced = false
  private createdVault = false

  constructor(deps: MigratorDeps, mode: 'dry-run' | 'migrate') {
    const options = deps.options ?? {}
    this.d = deps
    this.mode = mode
    this.o = {
      pageSize: options.pageSize ?? 200,
      recordsPerCommit: Math.min(options.recordsPerCommit ?? 200, 500),
      verifyDecryptEvery: Math.max(1, options.verifyDecryptEvery ?? 1),
      sampleSize: options.sampleSize ?? 60,
      deltaLookbackMs: options.deltaLookbackMs ?? 48 * 3600 * 1000,
      requireRecoverySlot: options.requireRecoverySlot ?? true,
      allowPendingRecordings: options.allowPendingRecordings ?? false,
      maxMissingMedia: Math.max(0, options.maxMissingMedia ?? 0),
      dryRunHeadMedia: options.dryRunHeadMedia ?? true,
      headConcurrency: options.headConcurrency ?? 6,
      storageKind: options.storageKind ?? 'argo_s3',
      confirmFence: options.confirmFence,
    }
    this.reader = new CountingReader(deps.reader)
    this.checkpoints = deps.checkpoints ?? new MemoryCheckpointStore()
    this.startedAtMs = deps.now()
    this.cp = this.freshCheckpoint('')
  }

  private freshCheckpoint(vaultId: string): MigrationCheckpoint {
    return {
      v: 1,
      vaultId,
      copyStartedAtMs: this.d.now(),
      phase: 'copy',
      revision: 0,
      done: {},
      cursors: {},
      source: emptyCounts(),
      quarantine: [],
      refusedMedia: [],
      pendingRecordings: [],
      unclassifiedUserFields: [],
      hasRecoverySlot: null,
      stats: newMapStats(),
      recordsPlaintextBytes: 0,
      reads: 0,
    }
  }

  private log(step: string): void {
    this.steps.push(step)
  }

  private async emit(phase: ProgressEvent['phase'], step: string, extra: Partial<ProgressEvent> = {}): Promise<void> {
    await this.d.onProgress?.({
      phase,
      step,
      reads: this.readsBefore + this.reader.reads,
      source: { ...this.cp.source },
      revision: this.snapshot?.revision,
      ...extra,
    })
    if (this.d.signal?.aborted) throw new MigrationAborted()
  }

  private mapContext(): MapContext {
    this.documents++
    return {
      uid: this.d.uid,
      dek: this.d.dek,
      verifyDecrypt: this.documents % this.o.verifyDecryptEvery === 0,
      stats: this.cp.stats,
      rng: this.d.rng,
    }
  }

  /** Map one document. A document that cannot be mapped is recorded and skipped. */
  private async guard<T>(path: string, id: string, map: (ctx: MapContext) => Promise<T>): Promise<T | null> {
    try {
      return await map(this.mapContext())
    } catch (err) {
      if (err instanceof Unmappable) {
        this.cp.quarantine.push({ path, id, reason: err.reason })
        return null
      }
      if (err instanceof RefusedMediaKey) {
        this.cp.refusedMedia.push({ path, id, key: err.key, reason: err.reason })
        return null
      }
      throw err
    }
  }

  // ------------------------------------------------------------ probes

  private async probeUnmapped(): Promise<void> {
    const before = this.reader.reads
    this.unmapped = []
    for (const item of UNMAPPED_COLLECTIONS) {
      const count = item.collection ? await this.reader.count(item.collection(this.d.uid)) : null
      this.unmapped.push({
        id: item.id,
        blocker: item.blocker,
        label: item.label,
        count,
        blocksSwitch: item.blocksSwitch,
        leftOnFirebase: item.leftOnFirebase === true,
        note: item.note,
      })
    }
    this.readsProbes += this.reader.reads - before
    await this.emit('probe', 'unmapped-counted')
  }

  private unmappedBlockers(): Blocker[] {
    const out: Blocker[] = []
    for (const item of this.unmapped) {
      if (!item.blocksSwitch) continue
      if (item.count === null) {
        // Nothing can vouch for a collection that blocks and cannot be counted.
        out.push({
          code: 'uncountable_collection',
          message: `${item.blocker} ${item.label}: blocks a switch and cannot be counted from a client.`,
        })
      } else if (item.count > 0) {
        out.push({
          code: 'unmapped_collection',
          message: `${item.blocker} ${item.label}: ${item.count} document(s) with no vault mapping.`,
        })
      }
    }
    return out
  }

  /** Findings of the copy itself: they exist as soon as the documents were read. */
  private copyBlockers(): Blocker[] {
    const out: Blocker[] = []
    const add = (code: BlockerCode, message: string): void => void out.push({ code, message })
    if (this.cp.quarantine.length > 0) {
      add('quarantine', `${this.cp.quarantine.length} document(s) could not be decoded or decrypted.`)
    }
    if (this.cp.refusedMedia.length > 0) {
      add('refused_media_key', `${this.cp.refusedMedia.length} document(s) name a media key the vault object route would refuse.`)
    }
    if (this.cp.pendingRecordings.length > 0 && !this.o.allowPendingRecordings) {
      add('pending_recording', `${this.cp.pendingRecordings.length} chat(s) have a call recording that is still uploading.`)
    }
    if (this.o.requireRecoverySlot && this.cp.hasRecoverySlot === false) {
      add('no_recovery_slot', 'The account has no recovery key slot, so the vault could not be opened with a recovery code.')
    }
    return out
  }

  // ------------------------------------------------------------ copy

  private async pages(
    collection: SourceCollection,
    cursor: string | undefined,
    each: (docs: SourceDoc[]) => Promise<void>,
  ): Promise<void> {
    let after = cursor
    for (;;) {
      const docs = await this.reader.getPage({ ...collection, orderBy: DOCUMENT_ID, startAfterId: after, limit: this.o.pageSize })
      if (docs.length > 0) {
        await each(docs)
        after = docs[docs.length - 1]!.id
      }
      if (docs.length < this.o.pageSize) return
    }
  }

  private async readUser(): Promise<MappedUser | null> {
    const path = `users/${this.d.uid}`
    const doc = await this.reader.getDoc(path)
    const mapped = await this.guard('users', this.d.uid, (ctx) => mapUser(doc, ctx))
    this.cp.source.profile = 1
    this.cp.source.preferences = 1
    if (mapped) {
      this.cp.unclassifiedUserFields = mapped.unclassifiedFields
      this.cp.hasRecoverySlot = mapped.keySlots.recovery !== undefined
    }
    return mapped
  }

  private async readChat(doc: SourceDoc, counts: Counts): Promise<{ record: ConversationDraft; drafts: RecordDraft[]; pending: boolean } | null> {
    counts.conversation++
    const mapped = await this.guard('chats', doc.id, (ctx) => mapChat(doc, ctx))
    if (!mapped) return null
    const path = `chats/${doc.id}/messages`
    const messages: OrderedMessage[] = []
    await this.pages({ path }, undefined, async (docs) => {
      for (const m of docs) {
        counts.message++
        const message = await this.guard(path, m.id, (ctx) =>
          mapMessage(m, { kind: mapped.record.kind, sessionId: mapped.sessionId }, ctx),
        )
        if (message) messages.push(message)
      }
    })
    const batches = batchMessages(doc.id, orderMessages(messages))
    mapped.record.batchCount = batches.length
    return { record: mapped.record, drafts: [mapped.record as RecordDraft, ...batches], pending: mapped.pendingRecording }
  }

  private async copy(sink: Sink): Promise<void> {
    const before = this.reader.reads
    const cp = this.cp
    try {
      if (!cp.done.user) {
        const mapped = this.user ?? (await this.readUser())
        if (mapped) await sink.write([mapped.profile, mapped.preferences])
        await sink.unit('user', (c) => void (c.done.user = true))
      }

      if (!cp.done.journals) {
        await this.pages(collectionFor('journals', this.d.uid), cp.cursors.journals, async (docs) => {
          const drafts: RecordDraft[] = []
          for (const doc of docs) {
            cp.source.entry++
            const draft = await this.guard('journals', doc.id, (ctx) => mapJournal(doc, ctx))
            if (draft) drafts.push(draft)
          }
          await sink.write(drafts)
          const last = docs[docs.length - 1]!.id
          await sink.unit('journals', (c) => void (c.cursors.journals = last))
        })
        await sink.unit('journals', (c) => void (c.done.journals = true))
      }

      if (!cp.done.chats) {
        await this.pages(collectionFor('chats', this.d.uid), cp.cursors.chats, async (docs) => {
          for (const doc of docs) {
            // One chat with all of its messages is one unit, so a restart never
            // continues in the middle of a conversation.
            const chat = await this.readChat(doc, cp.source)
            if (chat) {
              await sink.write(chat.drafts)
              if (chat.pending) cp.pendingRecordings.push(doc.id)
            }
            await sink.unit('chats', (c) => void (c.cursors.chats = doc.id))
          }
        })
        await sink.unit('chats', (c) => void (c.done.chats = true))
      }

      for (const { key, spec, count } of GENERIC_COLLECTIONS) {
        if (cp.done[key]) continue
        const collection = collectionFor(key, this.d.uid)
        await this.pages(collection, cp.cursors[key], async (docs) => {
          const drafts: RecordDraft[] = []
          for (const doc of docs) {
            cp.source[count]++
            const draft = await this.guard(collection.path, doc.id, (ctx) => mapGeneric(spec, doc, ctx))
            if (draft) drafts.push(draft)
          }
          await sink.write(drafts)
          const last = docs[docs.length - 1]!.id
          await sink.unit(key, (c) => void (c.cursors[key] = last))
        })
        await sink.unit(key, (c) => void (c.done[key] = true))
      }
    } finally {
      this.readsCopy += this.reader.reads - before
    }
  }

  // ------------------------------------------------------------ vault writes

  private commitSink(): Sink & { flush(): Promise<void> } {
    let dirty = false
    const flush = async (): Promise<void> => {
      if (this.buffer.length === 0 && !dirty) return
      const drafts = this.buffer
      this.buffer = []
      for (let i = 0; i < drafts.length; i += this.o.recordsPerCommit) {
        await this.commitDrafts(drafts.slice(i, i + this.o.recordsPerCommit))
      }
      dirty = false
      await this.saveCheckpoint()
    }
    return {
      write: async (drafts) => {
        for (const draft of drafts) this.cp.recordsPlaintextBytes += recordBytes(draft)
        this.buffer.push(...drafts)
      },
      unit: async (collection, mark) => {
        mark(this.cp)
        dirty = true
        // A finished collection is flushed too, so `done` is never ahead of the vault.
        if (this.buffer.length >= this.o.recordsPerCommit || this.cp.done[collection]) {
          await flush()
          await this.emit('copy', 'checkpoint', { collection })
        }
      },
      flush,
    }
  }

  private async saveCheckpoint(): Promise<void> {
    this.cp.revision = this.snapshot?.revision ?? 0
    this.cp.reads = this.readsBefore + this.reader.reads
    await this.checkpoints.save(this.d.uid, this.cp)
    // The API keeps a copy for support. It holds IDs, counts and reasons only.
    await this.d.api.migration({
      action: 'checkpoint',
      runId: this.d.runId,
      checkpoint: {
        v: 1,
        phase: this.cp.phase,
        revision: this.cp.revision,
        done: this.cp.done,
        cursors: this.cp.cursors,
        source: this.cp.source,
        quarantined: this.cp.quarantine.length,
        refusedMedia: this.cp.refusedMedia.length,
        reads: this.cp.reads,
      },
    })
  }

  /** The catalog rows of one stored revision, read back from the segments the manifest lists for it. */
  private async deltaFromStore(snapshot: VaultSnapshot, revision: number): Promise<CatalogDeltaItem[]> {
    const rows: CatalogDeltaItem[] = []
    for (const segment of snapshot.manifest?.segments ?? []) {
      if (segment.firstRevision !== revision) continue
      const object = await this.d.store.get(segment.key)
      if (!object) throw new MissingObjectError(segment.key)
      for (const record of await openSegment(this.d.dek, object.bytes, snapshot.header.vaultId, segment)) {
        rows.push(catalogDeltaFor(record, segment.key))
      }
    }
    return rows
  }

  private async commitCatalog(snapshot: VaultSnapshot, delta: CatalogDeltaItem[]): Promise<void> {
    const revision = snapshot.revision
    await this.d.api.commitRevision({
      operationId: await operationIdFor(snapshot.header.vaultId, revision),
      // The account is on generation 0 until the switch.
      storageGeneration: 0,
      expectedPredecessor: revision - 1,
      revision,
      manifestKey: snapshot.pointer!.manifestKey,
      manifestSha256: snapshot.pointer!.manifestSha256,
      migrationRunId: this.d.runId,
      delta,
    })
  }

  /** One vault revision, then its catalog commit. */
  private async commitDrafts(drafts: RecordDraft[]): Promise<void> {
    if (drafts.length === 0) return
    const base = this.snapshot!
    const revision = base.revision + 1
    const operationId = await operationIdFor(base.header.vaultId, revision)
    const input = {
      records: drafts,
      operationId,
      deviceId: this.d.deviceId,
      committedAtMs: this.d.now(),
      rng: this.d.rng,
    }

    if (this.firstCommit) {
      this.firstCommit = false
      // An earlier attempt may have stored this revision's manifest and died
      // before the pointer. `commit` then adopts that manifest, whose records
      // are not necessarily these. Adopt it knowingly, then write these records
      // as the next revision.
      if (await this.d.store.head(manifestKey(revision, operationId))) {
        const adopted = await commit(this.d.store, this.d.dek, base, input)
        if (adopted.status !== 'committed') throw new Error('The vault pointer changed during the migration')
        this.snapshot = await readVault(this.d.store, this.d.dek)
        await this.commitCatalog(this.snapshot, await this.deltaFromStore(this.snapshot, revision))
        this.log(`adopted an unfinished revision ${revision}`)
        await this.commitDrafts(drafts)
        return
      }
    }

    const result = await commit(this.d.store, this.d.dek, base, input)
    if (result.status !== 'committed') {
      // Nobody else writes this vault before the switch.
      throw new Error('The vault pointer changed during the migration')
    }
    this.snapshot = result.snapshot
    const segments = (result.snapshot.manifest?.segments ?? []).filter((s) => s.firstRevision === revision)
    const delta =
      segments.length === 1
        ? drafts.map((draft) => catalogDeltaFor({ ...draft, rev: revision } as VaultRecord, segments[0]!.key))
        : await this.deltaFromStore(result.snapshot, revision)
    await this.commitCatalog(result.snapshot, delta)
  }

  /** Create the vault, or open the one an earlier attempt created, and bring the catalog level with it. */
  private async openVault(status: MigrationStatus): Promise<void> {
    const vaultId = status.vaultId
    if (!vaultId) throw new Error('The migration API did not name a vault ID')
    this.vaultId = vaultId
    const header = await this.d.store.get(HEADER_KEY)
    if (!header) {
      const before = this.reader.reads
      this.user = await this.readUser()
      this.readsCopy += this.reader.reads - before
      const keySlots: Record<string, WrappedKeyEnvelope> = this.user?.keySlots ?? {}
      const early = [...this.unmappedBlockers(), ...this.copyBlockers().filter((b) => b.code === 'no_recovery_slot')]
      // Known blockers stop the run here, before the first object is written.
      if (early.length > 0) throw new Blocked(early)
      this.snapshot = await createVault(this.d.store, this.d.dek, {
        vaultId, createdAtMs: this.d.now(), keySlots, rng: this.d.rng,
      })
      this.createdVault = true
      this.log('vault header written')
      return
    }
    if (parseHeader(header.bytes).vaultId !== vaultId) {
      throw new Error('Storage already holds a vault with a different ID than the one the API assigned')
    }
    const early = this.unmappedBlockers()
    if (early.length > 0) throw new Blocked(early)
    this.snapshot = await readVault(this.d.store, this.d.dek)
    const catalogHead = status.headRevision ?? 0
    if (this.snapshot.revision === catalogHead + 1) {
      // The pointer was written and the catalog commit was lost.
      await this.commitCatalog(this.snapshot, await this.deltaFromStore(this.snapshot, this.snapshot.revision))
      this.log(`replayed revision ${this.snapshot.revision} to the catalog`)
    } else if (this.snapshot.revision !== catalogHead) {
      throw new Error(`The vault is at revision ${this.snapshot.revision} and the catalog at ${catalogHead}`)
    }
  }

  private async loadCheckpoint(): Promise<void> {
    const saved = await this.checkpoints.load(this.d.uid)
    // A checkpoint is only as good as the vault it describes: same vault, and
    // the vault holds at least the revision the checkpoint was taken at.
    const usable =
      !this.createdVault &&
      saved !== null && saved.v === 1 && saved.vaultId === this.vaultId && saved.revision <= (this.snapshot?.revision ?? 0)
    if (usable) {
      this.cp = saved
      this.readsBefore = saved.reads
      this.log(`continuing from a checkpoint at revision ${saved.revision}`)
    } else {
      this.cp.vaultId = this.vaultId!
      if (saved) await this.checkpoints.clear(this.d.uid)
    }
  }

  // ------------------------------------------------------------ verification

  /** `list` for the manifests of one revision, which the object URL route cannot provide. */
  private listingStore(): ObjectStore {
    const store = this.d.store
    const vaultId = this.vaultId!
    return {
      get: (key) => store.get(key),
      put: () => Promise.reject(new Error('verification does not write')),
      list: async (prefix) => {
        const match = new RegExp(`^${MANIFEST_PREFIX}(\\d{12})-$`).exec(prefix)
        if (!match) return store.list(prefix)
        const revision = Number(match[1])
        return [manifestKey(revision, await operationIdFor(vaultId, revision))]
      },
    }
  }

  private async headAll(refs: string[]): Promise<void> {
    const todo = refs.filter((ref) => !this.headCache.has(ref) || this.headCache.get(ref) === null)
    await pool(todo, this.o.headConcurrency, async (ref) => {
      const found = await this.d.store.head(ref)
      this.headCache.set(ref, found ? (found.bytes ?? 0) : null)
      if (found) this.missingMedia.delete(ref)
      else this.missingMedia.add(ref)
    })
  }

  /** Missing media objects, when there are more than the run tolerates. They stay in the report either way. */
  private blockingMissingMedia(): string[] {
    return this.missingMedia.size > this.o.maxMissingMedia ? [...this.missingMedia].sort() : []
  }

  private checkOrder(state: VaultState): string[] {
    const problems: string[] = []
    const live = new Map(liveRecords(state).map((r) => [r.id, r]))
    for (const record of live.values()) {
      if (!isConversation(record)) continue
      const seen = new Set<string>()
      let previous: Message | null = null
      for (let batch = 0; batch < record.batchCount; batch++) {
        const held = live.get(`${record.id}#${String(batch).padStart(6, '0')}`)
        if (!held || !isMessages(held)) {
          problems.push(`Conversation ${record.id}: batch ${batch} is missing`)
          continue
        }
        if (held.messages.length === 0) problems.push(`Conversation ${record.id}: batch ${batch} is empty`)
        for (const message of held.messages) {
          if (seen.has(message.id)) problems.push(`Conversation ${record.id}: message ${message.id} appears twice`)
          seen.add(message.id)
          if (previous && message.atMs < previous.atMs) {
            problems.push(`Conversation ${record.id}: message ${message.id} is out of order`)
          }
          previous = message
        }
      }
    }
    for (const record of live.values()) {
      if (!isMessages(record)) continue
      const parent = live.get(record.conversationId)
      if (!parent || !isConversation(parent) || record.batch >= parent.batchCount) {
        problems.push(`Message batch ${record.id} is outside its conversation`)
      }
    }
    return problems
  }

  private async sampleDecrypt(state: VaultState): Promise<string[]> {
    const problems: string[] = []
    const records = liveRecords(state)
    const stride = Math.max(1, Math.ceil(records.length / Math.max(1, this.o.sampleSize)))
    for (let i = 0; i < records.length; i += stride) {
      const record = records[i]!
      try {
        if (isEntry(record)) await openEntry(this.d.dek, record)
        else if (isConversation(record)) await openFields(this.d.dek, record.fields)
        else if (isMessages(record)) for (const m of record.messages) await openMessage(this.d.dek, m)
        else if (isGeneric(record)) await openGeneric(this.d.dek, record)
      } catch {
        problems.push(`Record ${record.id} does not decrypt`)
      }
    }
    return problems
  }

  /**
   * Read the finished vault back with the reference reader logic and compare
   * it with the source: hash chain and every segment, counts per type, message
   * order, a HEAD on every media reference, and sample decryptions.
   */
  private async verify(source: Counts): Promise<Blocker[]> {
    const out: Blocker[] = []
    const add = (code: BlockerCode, message: string): void => void out.push({ code, message })
    const lastSeen = this.snapshot
      ? { revision: this.snapshot.revision, manifestSha256: this.snapshot.pointer?.manifestSha256 }
      : undefined
    const report = await verifyVault(this.listingStore(), this.d.dek, { skipMedia: true, lastSeen })
    for (const problem of report.problems) add('vault_verify', problem)
    if (!report.snapshot) return out
    if (report.snapshot.manifest && !report.chainComplete) add('vault_verify', 'The manifest hash chain does not reach revision 1')
    this.snapshot = report.snapshot
    const state = report.snapshot.state

    const vault = countVault(state)
    this.vaultCounts = vault
    if (!sameCounts(source, vault)) {
      for (const key of Object.keys(vault) as (keyof Counts)[]) {
        if (source[key] !== vault[key]) add('count_mismatch', `${key}: ${source[key]} in Firestore, ${vault[key]} in the vault`)
      }
    }
    for (const problem of this.checkOrder(state)) add('message_order', problem)

    await this.headAll(allMediaRefs(state).map((m) => m.ref))
    for (const ref of this.blockingMissingMedia()) add('missing_media', `Media object ${ref} does not answer HEAD`)

    for (const problem of await this.sampleDecrypt(state)) add('sample_decrypt', problem)
    out.push(...this.copyBlockers(), ...this.unmappedBlockers())
    return out
  }

  // ------------------------------------------------------------ final delta

  private async narrow(collection: SourceCollection, field: string, bound: SourcePageQuery['filters']): Promise<SourceDoc[]> {
    const out: SourceDoc[] = []
    let after: { value: unknown; id: string } | undefined
    let afterId: string | undefined
    for (;;) {
      const query: SourcePageQuery = {
        path: collection.path,
        filters: [...(collection.filters ?? []), ...(bound ?? [])],
        orderBy: field,
        limit: this.o.pageSize,
      }
      if (field === DOCUMENT_ID) query.startAfterId = afterId
      else query.startAfter = after
      const docs = await this.reader.getPage(query)
      out.push(...docs)
      if (docs.length < this.o.pageSize) return out
      const last = docs[docs.length - 1]!
      afterId = last.id
      after = { value: last.data[field], id: last.id }
    }
  }

  /** Records of one type the vault holds live, by ID. */
  private liveOf(predicate: (record: VaultRecord) => boolean): Map<string, VaultRecord> {
    const out = new Map<string, VaultRecord>()
    for (const record of liveRecords(this.snapshot!.state)) if (predicate(record)) out.set(record.id, record)
    return out
  }

  private changed(existing: VaultRecord | undefined, draft: RecordDraft): boolean {
    return !existing || stripRev(existing) !== stripRev(draft)
  }

  private tombstone(record: VaultRecord): RecordDraft {
    return {
      t: 'tombstone',
      id: record.id,
      itemType: record.t,
      deletedAtMs: this.d.now(),
      releasedRefs: mediaRefs(record).map((m) => m.ref),
    }
  }

  /**
   * One flat collection after the fence: the narrow query first, then a count.
   * When the count disagrees with the vault, or the narrow query has no index,
   * that collection is read again in full and deletions become tombstones.
   */
  private async deltaCollection(
    key: Exclude<CollectionKey, 'user' | 'chats'>,
    held: Map<string, VaultRecord>,
    idOf: (docId: string) => string,
    map: (doc: SourceDoc) => Promise<RecordDraft | null>,
    out: RecordDraft[],
  ): Promise<number> {
    const collection = collectionFor(key, this.d.uid)
    const rule = DELTA_RULES[key]
    const since = this.cp.copyStartedAtMs - this.o.deltaLookbackMs
    const expected = new Map(held)
    const seen = new Map<string, RecordDraft>()
    let strategy = 'rescan'
    if (rule.field !== null) {
      try {
        const bound: SourcePageQuery['filters'] =
          rule.kind === 'dateId'
            ? [{ field: DOCUMENT_ID, op: '>=', value: dateKey(since) }]
            : [{ field: rule.field, op: '>', value: { timestampMs: since } }]
        for (const doc of await this.narrow(collection, rule.field, bound)) {
          const draft = await map(doc)
          if (draft) seen.set(draft.id, draft)
        }
        strategy = 'narrow'
        if (key === 'journals') this.delta.journalsIndexAvailable = true
      } catch (err) {
        if (!(err instanceof MissingIndexError)) throw err
        if (key === 'journals') this.delta.journalsIndexAvailable = false
      }
    }
    const sourceCount = await this.reader.count(collection)
    const merged = new Set([...expected.keys(), ...seen.keys()])
    if (strategy === 'rescan' || merged.size !== sourceCount) {
      strategy = strategy === 'narrow' ? 'narrow, then rescan (count differed)' : 'rescan'
      seen.clear()
      const present = new Set<string>()
      await this.pages(collection, undefined, async (docs) => {
        for (const doc of docs) {
          // Present even when it cannot be mapped: such a document is
          // quarantined, never treated as deleted.
          present.add(idOf(doc.id))
          const draft = await map(doc)
          if (draft) seen.set(draft.id, draft)
        }
      })
      for (const [id, record] of expected) {
        if (!present.has(id)) {
          out.push(this.tombstone(record))
          this.delta.tombstones++
        }
      }
    }
    for (const draft of seen.values()) if (this.changed(expected.get(draft.id), draft)) out.push(draft)
    this.delta.strategy[key] = strategy
    return sourceCount
  }

  private async deltaChats(out: RecordDraft[], source: Counts): Promise<void> {
    const conversations = this.liveOf(isConversation)
    const batches = this.liveOf(isMessages)
    const present = new Set<string>()
    // Chat documents are read again: a rename or a recording pointer changes no
    // timestamp a query could find. Messages are only read where they changed.
    await this.pages(collectionFor('chats', this.d.uid), undefined, async (docs) => {
      for (const doc of docs) {
        source.conversation++
        present.add(doc.id)
        const path = `chats/${doc.id}/messages`
        const messageCount = await this.reader.count({ path })
        source.message += messageCount
        const found = conversations.get(doc.id)
        const existing = found && isConversation(found) ? found : undefined
        const held: Message[] = []
        if (existing) {
          for (let b = 0; b < existing.batchCount; b++) {
            const batch = batches.get(`${doc.id}#${String(b).padStart(6, '0')}`)
            if (batch && isMessages(batch)) held.push(...batch.messages)
          }
        }
        const mapped = await this.guard('chats', doc.id, (ctx) => mapChat(doc, ctx))
        if (!mapped) continue
        if (mapped.pendingRecording && !this.cp.pendingRecordings.includes(doc.id)) this.cp.pendingRecordings.push(doc.id)
        const chat = { kind: mapped.record.kind, sessionId: mapped.sessionId }

        let ordered: Message[] = held
        const last = held[held.length - 1]
        if (existing && last && (mapped.record.updatedAtMs !== existing.updatedAtMs || messageCount !== held.length)) {
          // Everything from the millisecond of the last copied message on, so
          // ties inside that millisecond are ordered from the source again.
          const tail: OrderedMessage[] = []
          for (const m of await this.narrow({ path }, 'createdAt', [{ field: 'createdAt', op: '>=', value: { timestampMs: last.atMs } }])) {
            const message = await this.guard(path, m.id, (ctx) => mapMessage(m, chat, ctx))
            if (message) tail.push(message)
          }
          ordered = [...held.filter((m) => m.atMs < last.atMs), ...orderMessages(tail)]
        }
        if (ordered.length !== messageCount) {
          // A new chat, or the tail did not explain the count: read this chat's messages again.
          const all: OrderedMessage[] = []
          await this.pages({ path }, undefined, async (page) => {
            for (const m of page) {
              const message = await this.guard(path, m.id, (ctx) => mapMessage(m, chat, ctx))
              if (message) all.push(message)
            }
          })
          ordered = orderMessages(all)
        }

        const rebuilt = batchMessages(doc.id, ordered)
        mapped.record.batchCount = rebuilt.length
        if (this.changed(existing, mapped.record as RecordDraft)) out.push(mapped.record as RecordDraft)
        for (const batch of rebuilt) if (this.changed(batches.get(batch.id), batch)) out.push(batch)
        const before = existing ? existing.batchCount : 0
        for (let b = rebuilt.length; b < before; b++) {
          const stale = batches.get(`${doc.id}#${String(b).padStart(6, '0')}`)
          if (stale) out.push(this.tombstone(stale))
        }
      }
    })
    for (const [id, record] of conversations) {
      if (present.has(id)) continue
      out.push(this.tombstone(record))
      this.delta.tombstones++
      for (const batch of batches.values()) {
        if (isMessages(batch) && batch.conversationId === id) out.push(this.tombstone(batch))
      }
    }
    this.delta.strategy.chats = 'chat documents read again; messages from the last copied one'
  }

  /** After the fence: find what changed since the copy began and commit it. Returns the source counts. */
  private async finalDelta(): Promise<Counts> {
    const before = this.reader.reads
    const source = emptyCounts()
    const out: RecordDraft[] = []
    try {
      const live = this.liveOf(() => true)
      const user = await this.readUser()
      source.profile = 1
      source.preferences = 1
      if (user) {
        for (const draft of [user.profile, user.preferences]) if (this.changed(live.get(draft.id), draft)) out.push(draft)
      }

      source.entry = await this.deltaCollection(
        'journals',
        this.liveOf(isEntry),
        (id) => id,
        (doc) => this.guard('journals', doc.id, (ctx) => mapJournal(doc, ctx)),
        out,
      )
      await this.deltaChats(out, source)
      for (const { key, spec, count } of GENERIC_COLLECTIONS) {
        const path = collectionFor(key, this.d.uid).path
        const held = this.liveOf(
          (r) => isGeneric(r) && r.t === spec.t && (spec.kind === undefined ? true : r.kind === spec.kind),
        )
        source[count] += await this.deltaCollection(
          key,
          held,
          spec.idFor,
          (doc) => this.guard(path, doc.id, (ctx) => mapGeneric(spec, doc, ctx)),
          out,
        )
      }
    } finally {
      this.readsDelta += this.reader.reads - before
    }

    this.delta.ran = true
    this.delta.recordsWritten = out.length
    for (let i = 0; i < out.length; i += this.o.recordsPerCommit) {
      await this.commitDrafts(out.slice(i, i + this.o.recordsPerCommit))
    }
    this.cp.source = source
    await this.emit('delta', 'delta-committed')
    return source
  }

  // ------------------------------------------------------------ report

  private report(outcome: Outcome, error?: string): MigrationReport {
    const thisRun = this.reader.reads
    const s = this.cp.source
    const chats = s.conversation
    // What a full run still has to read after this one: for a dry run, the whole
    // run again. The delta part assumes nothing changed during the copy.
    const deltaFloor =
      1 + chats + chats + readsForCount(s.entry) + 5 + s.state +
      (this.delta.journalsIndexAvailable === false ? s.entry : 0)
    const estimatedRemaining = this.mode === 'dry-run' ? this.readsCopy + this.readsProbes + deltaFloor : 0
    const refs = this.mode === 'dry-run' ? this.dryRefs.size : this.headCache.size
    let bytes = 0
    for (const size of this.headCache.values()) bytes += size ?? 0
    const plain = this.cp.recordsPlaintextBytes
    const commits = Math.max(1, Math.ceil((s.entry + s.conversation + Math.ceil(s.message / 50) + s.report + s.memory + s.state + 2) / this.o.recordsPerCommit))
    return {
      mode: this.mode,
      outcome,
      uid: this.d.uid,
      runId: this.mode === 'dry-run' ? null : this.d.runId,
      vaultId: this.vaultId,
      startedAtMs: this.startedAtMs,
      finishedAtMs: this.d.now(),
      source: { ...s },
      vault: this.vaultCounts,
      vaultRevision: this.snapshot?.revision ?? 0,
      mapping: MAPPING_TABLE,
      quarantine: [...this.cp.quarantine],
      refusedMedia: [...this.cp.refusedMedia],
      pendingRecordings: [...this.cp.pendingRecordings],
      unmapped: this.unmapped,
      unclassifiedUserFields: [...this.cp.unclassifiedUserFields],
      stats: this.cp.stats,
      media: { refs, checked: this.headCache.size, missing: [...this.missingMedia].sort(), bytes },
      estimatedBytes: {
        recordsPlaintext: plain,
        // base64 of the ciphertext, a manifest of about 1 KiB per commit, the header and the pointer.
        vaultObjects: Math.ceil((plain * 4) / 3) + commits * 1400 + 2048,
      },
      delta: this.delta,
      firestoreReads: {
        thisRun,
        cumulative: this.readsBefore + thisRun,
        probes: this.readsProbes,
        copy: this.readsCopy,
        delta: this.readsDelta,
        estimatedRemaining,
        formula: READ_FORMULA,
      },
      blockers: this.blockers,
      steps: this.steps,
      ...(error === undefined ? {} : { error }),
    }
  }

  // ------------------------------------------------------------ entry points

  async dryRun(): Promise<MigrationReport> {
    await this.probeUnmapped()
    // Same reads and the same mapping as a migration. The records are measured and dropped.
    const sink: Sink = {
      write: async (drafts) => {
        for (const draft of drafts) {
          this.cp.recordsPlaintextBytes += recordBytes(draft)
          for (const m of mediaRefs({ ...draft, rev: 1 } as VaultRecord)) this.dryRefs.add(m.ref)
        }
      },
      unit: async (collection, mark) => {
        mark(this.cp)
        if (this.cp.done[collection]) await this.emit('copy', 'collection-read', { collection })
      },
    }
    await this.copy(sink)

    // Does the narrow journals query of the delta have its index? One read.
    const before = this.reader.reads
    try {
      const journals = collectionFor('journals', this.d.uid)
      await this.reader.getPage({
        path: journals.path,
        filters: [...(journals.filters ?? []), { field: 'updatedAt', op: '>', value: { timestampMs: this.d.now() } }],
        orderBy: 'updatedAt',
        limit: 1,
      })
      this.delta.journalsIndexAvailable = true
    } catch (err) {
      if (!(err instanceof MissingIndexError)) throw err
      this.delta.journalsIndexAvailable = false
    }
    this.readsProbes += this.reader.reads - before

    if (this.o.dryRunHeadMedia) {
      await this.headAll([...this.dryRefs].sort())
      await this.emit('verify', 'media-checked')
    }
    this.blockers = [...this.unmappedBlockers(), ...this.copyBlockers()]
    for (const ref of this.blockingMissingMedia()) {
      this.blockers.push({ code: 'missing_media', message: `Media object ${ref} does not answer HEAD` })
    }
    this.log('dry run: nothing was written')
    return this.report('dry-run')
  }

  async migrate(): Promise<MigrationReport> {
    let status: MigrationStatus
    try {
      status = await this.d.api.migration({ action: 'start', runId: this.d.runId })
    } catch (err) {
      if (isNotAllowed(err)) throw new MigrationNotAllowed()
      throw err
    }
    if (status.runState === 'switched') {
      this.vaultId = status.vaultId ?? null
      this.log('this run already switched the account')
      return this.report('switched')
    }
    if (status.runState === 'failed' || status.runState === 'rolled_back') throw new MigrationRunFinished(status.runState)
    this.fenced = status.runState === 'fenced'

    try {
      await this.emit('start', 'started')
      await this.probeUnmapped()
      await this.openVault(status)
      await this.loadCheckpoint()

      if (this.cp.phase !== 'copied') {
        const sink = this.commitSink()
        await this.copy(sink)
        await sink.flush()
        this.cp.phase = 'copied'
        await this.saveCheckpoint()
        await this.emit('copy', 'checkpoint')
        this.log(`copy complete at revision ${this.snapshot!.revision}`)
      }

      if (!this.fenced) {
        const findings = await this.verify(this.cp.source)
        if (findings.length > 0) throw new Blocked(findings)
        await this.d.api.migration({
          action: 'counts', runId: this.d.runId, counts: { source: { ...this.cp.source }, vault: { ...this.vaultCounts! } },
        })
        await this.emit('verify', 'verified')
        this.log('copy verified')

        if (this.o.confirmFence) {
          const go = await this.o.confirmFence({
            source: { ...this.cp.source }, vault: { ...this.vaultCounts! }, reads: this.readsBefore + this.reader.reads,
          })
          if (!go) {
            this.log('stopped before the fence; the account is unchanged')
            return this.report('cancelled')
          }
        }
        await this.d.api.migration({ action: 'fence', runId: this.d.runId })
        this.fenced = true
        this.log('fenced: old clients can no longer save')
        await this.emit('fence', 'fenced')
      }

      const source = await this.finalDelta()
      const findings = await this.verify(source)
      if (findings.length > 0) throw new Blocked(findings)
      await this.emit('verify', 'verified-after-fence')
      await this.d.api.migration({
        action: 'counts', runId: this.d.runId, counts: { source: { ...source }, vault: { ...this.vaultCounts! } },
      })
      await this.emit('counts', 'counts-recorded')
      await this.d.api.migration({ action: 'switch', runId: this.d.runId, storageKind: this.o.storageKind })
      this.log('switched')
      await this.checkpoints.clear(this.d.uid)
      await this.emit('switch', 'switched')
      return this.report('switched')
    } catch (err) {
      if (err instanceof MigrationAborted) {
        this.log('stopped; continue with the same run ID')
        return this.report('aborted')
      }
      const blocked = err instanceof Blocked
      if (blocked) this.blockers = err.blockers
      const reason = blocked ? `blocked: ${err.blockers.map((b) => b.code).join(', ')}` : describeError(err)
      // Leave the account on Firestore. Before the fence the run is failed;
      // after it only a rollback reopens Firestore for old clients.
      try {
        if (this.fenced) {
          await this.d.api.migration({ action: 'rollback', runId: this.d.runId })
          this.log('rolled back: the account is on Firestore and old clients can save again')
        } else {
          await this.d.api.migration({ action: 'fail', runId: this.d.runId, error: reason.slice(0, 500) })
          this.log('run failed: the account is unchanged, on Firestore')
        }
      } catch (undo) {
        const undoReason = undo instanceof MigrationApiError ? undo.code : describeError(undo)
        this.log(
          this.fenced
            ? `ROLLBACK DID NOT COMPLETE (${undoReason}). The account may still be fenced. Run Roll back.`
            : `could not mark the run failed (${undoReason})`,
        )
        return this.report('failed', `${reason}; then ${undoReason}`)
      }
      return blocked ? this.report('blocked') : this.report('failed', reason)
    }
  }
}

// ---------------------------------------------------------------- public API

export interface Migrator {
  /**
   * Read and map everything, write nothing: no object write, no API call other
   * than the HEAD of media references. Returns the report a migration would
   * start from, including the Firestore reads it used and the reads a full run
   * will use.
   */
  dryRun(): Promise<MigrationReport>
  /**
   * Run or continue the migration. Resolves with a report whose outcome is
   * `switched`, `blocked`, `failed`, `cancelled` (the fence was declined) or
   * `aborted` (stopped through the signal). Throws MigrationNotAllowed when the
   * server refuses the account, before anything is read or written.
   */
  migrate(): Promise<MigrationReport>
  /**
   * Return the account to Firestore. Allowed until the first write of a
   * switched account. After that the API answers `reconcile_required` (409),
   * surfaced as MigrationApiError.
   */
  rollback(): Promise<MigrationStatus>
}

export function createMigrator(deps: MigratorDeps): Migrator {
  return {
    dryRun: () => new Run(deps, 'dry-run').dryRun(),
    migrate: () => new Run(deps, 'migrate').migrate(),
    rollback: async () => {
      try {
        return await deps.api.migration({ action: 'rollback', runId: deps.runId })
      } catch (err) {
        if (isNotAllowed(err)) throw new MigrationNotAllowed()
        throw err
      }
    },
  }
}
