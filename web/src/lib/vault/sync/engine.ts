// The sync engine: drains the pending operation queue into the vault and the
// catalog, one operation at a time, in staging order.
//
// One operation goes through three steps, and its progress is written to the
// pending store before each step whose outcome could be lost:
//
//   1. Upload the new immutable objects and the manifest revision. All are new
//      keys written with If-None-Match: *, so repeating the step is harmless.
//   2. Replace the pointer conditionally against the one that was read. This
//      write is the commit. On a conflict the head is read again, the
//      operation is rebased (see mutations.ts) and retried with a new revision
//      number and the same operation ID.
//   3. Submit the revision and its catalog delta to the API. The API stores the
//      answer by operation ID, so repeating the call returns the first answer.
//
// What happens when a step is interrupted or its response is lost:
//
//   after 1  The row says `staged` or `objectsUploaded`. On resume the head is
//            read; the operation is not on it, so it is planned and committed
//            again. A manifest left by the first try is reused when the head is
//            unchanged; otherwise it is an orphan no pointer names.
//   after 2  The row says `objectsUploaded` with the attempted revision. On
//            resume the head is read and searched for that attempt (operation
//            ID of the head manifest, or the attempt's segments further back).
//            Found: the row moves to `pointerCommitted` with the delta rebuilt
//            from the vault, and no second revision is written.
//   after 3  The row says `pointerCommitted`. The same request is sent again
//            and the API answers `replayed`.
//
// On start, and after any failure, the vault head is compared with the catalog
// head. Revisions the catalog lacks are rebuilt from the vault and submitted in
// order, whoever wrote them.
//
// Refusals that mean "stop writing" (stale storage generation, paused writes,
// client too old, a read-only future format, a pointer older than one already
// seen) stop the queue, keep every staged change, and are reported through
// `status` for the UI.

import {
  MissingObjectError,
  POINTER_KEY,
  openPointer,
  readHeader,
  verifyKeyCheck,
  type VaultHeader,
  RollbackError,
  SEGMENT_PREFIX,
  UnsupportedFormatVersionError,
  commit,
  manifestKey,
  manifestRevisionPrefix,
  readVault,
  sha256Hex,
  type LastSeen,
  type ObjectStore,
  type PutCondition,
  type StoredObject,
  emptyState, applyRecords, parseRecord, sealField, utf8, isConversation, messagesBatchId, chunkMapId,
  type RecordDraft, type VaultRecord,
  type VaultSnapshot,
} from '@argo/vault'
import { AccountChangedError, ObjectUrlError, VaultStorageError } from '../storage/objectUrls'
import { VaultLockedError } from '../format/sessionKey'
import {
  CLIENT_FORMAT_VERSION,
  CatalogError,
  CatalogNetworkError,
  ClientUpdateRequiredError,
  MAX_DELTA_ROWS,
  PredecessorMismatchError,
  StaleGenerationError,
  VaultUnavailableError,
  WritesPausedError,
  catalogErrorFor,
  type CatalogApi,
  type CommitRequest,
  type DeltaRow,
} from './catalogClient'
import { deltaRow, openRecordObject } from './delta'
import { derivedUuid, planRebase, type ConflictNote, type Mutation } from './mutations'
import type { CommittedRevision, PendingOperation, PendingOperationStore } from './pendingStore'

export type SyncBlock =
  /** The account moved to another storage generation. Reload the account before writing. */
  | 'stale_generation'
  /** A migration, provider switch or rollback holds writes. Retry later. */
  | 'writes_paused'
  /** This build is too old to write to the account. */
  | 'client_update_required'
  /** The vault declares a newer format: it opens read-only. */
  | 'read_only_format'
  /** The pointer in storage is older than a revision this device already saw. */
  | 'rollback_detected'
  /** No data key is installed for the session. */
  | 'locked'

export type SyncPhase = 'idle' | 'syncing' | 'offline' | 'blocked' | 'error'

export interface SyncStatus {
  phase: SyncPhase
  /** Set when `phase` is `blocked`. */
  block: SyncBlock | null
  /** Changes staged on this device that the catalog has not accepted yet. */
  pending: number
  /** Extra facts for the message the UI shows. Never content. */
  detail: { storageGeneration?: number | null; minFormatVersion?: number | null; message?: string }
  /** Conflict siblings and recovered copies created since the session started. */
  notes: ConflictNote[]
}

/** Blocks that a later attempt cannot clear on its own. */
const STICKY: ReadonlySet<SyncBlock> = new Set([
  'stale_generation',
  'client_update_required',
  'read_only_format',
  'rollback_detected',
])

export interface SyncEngineOptions {
  metadataOnly?: boolean
  fileMode?: boolean
  uid: string
  vaultId: string
  storageGeneration: number
  store: ObjectStore
  catalog: CatalogApi
  pending: PendingOperationStore
  /** The session data key. Throws VaultLockedError when the app is locked. */
  dek: () => CryptoKey
  deviceId: string
  now?: () => number
  /** How often one operation is rebased onto a moving head before the pass gives up. Default 8. */
  maxRebaseAttempts?: number
  /** Start a pass as soon as a change is staged. Default true; tests turn it off to step through a commit. */
  autoDrain?: boolean
}

const LAST_SEEN = 'lastSeen'
const MAX_MUTATIONS = 200

/** Passes writes through and reports the two moments the engine must record. */
class StepStore implements ObjectStore {
  readonly segmentKeys: string[] = []
  constructor(
    private readonly inner: ObjectStore,
    private readonly beforePointer: (segmentKeys: string[]) => Promise<void>,
  ) {}
  get(key: string): Promise<StoredObject | null> {
    return this.inner.get(key)
  }
  list(prefix: string): Promise<string[]> {
    return this.inner.list(prefix)
  }
  async put(key: string, bytes: Uint8Array, condition?: PutCondition): Promise<{ etag: string }> {
    if (key === POINTER_KEY) await this.beforePointer(this.segmentKeys)
    const result = await this.inner.put(key, bytes, condition)
    if (key.startsWith(SEGMENT_PREFIX)) this.segmentKeys.push(key)
    return result
  }
}

function stable(value: unknown): string {
  if (Array.isArray(value)) return `[${value.map(stable).join(',')}]`
  if (value && typeof value === 'object') {
    const record = value as Record<string, unknown>
    return `{${Object.keys(record)
      .filter((k) => record[k] !== undefined)
      .sort()
      .map((k) => `${JSON.stringify(k)}:${stable(record[k])}`)
      .join(',')}}`
  }
  return JSON.stringify(value) ?? 'null'
}

/** Whether a stored record is this draft, ignoring the revision commit assigned. */
function sameDraft(a: unknown, b: unknown): boolean {
  const strip = (value: unknown) => {
    const copy = { ...(value as Record<string, unknown>) }
    delete copy.rev
    return stable(copy)
  }
  return strip(a) === strip(b)
}

export class VaultSyncEngine {
  readonly uid: string
  readonly vaultId: string
  private storageGeneration: number
  private readonly store: ObjectStore & { getMany?: (keys: string[]) => Promise<(StoredObject | null)[]> }
  private readonly catalog: CatalogApi
  private readonly pending: PendingOperationStore
  private readonly dek: () => CryptoKey
  private readonly deviceId: string
  private readonly now: () => number
  private readonly maxRebase: number
  private readonly autoDrain: boolean

  private snapshot: VaultSnapshot | null = null
  private header: VaultHeader | null = null
  private lastSeen: LastSeen | null = null
  private queue: PendingOperation[] = []
  private queueLoaded = false
  private readonly metadataOnly: boolean
  fileMode = false
  private reconciled = false
  private running: Promise<SyncStatus> | null = null
  private rerun = false
  private disposed = false
  private current: SyncStatus = { phase: 'idle', block: null, pending: 0, detail: {}, notes: [] }
  private readonly statusListeners = new Set<(status: SyncStatus) => void>()
  private readonly changeListeners = new Set<(itemIds: string[]) => void>()
  private readonly opened = new Map<string, VaultRecord[]>()
  private readonly commitWaiters = new Map<string, ((notes: ConflictNote[] | null) => void)[]>()

  constructor(options: SyncEngineOptions) {
    this.metadataOnly = options.metadataOnly ?? false
    this.uid = options.uid
    this.fileMode = options.fileMode ?? false
    this.vaultId = options.vaultId
    this.storageGeneration = options.storageGeneration
    this.store = options.store
    this.catalog = options.catalog
    this.pending = options.pending
    this.dek = options.dek
    this.deviceId = options.deviceId
    this.now = options.now ?? Date.now
    this.maxRebase = options.maxRebaseAttempts ?? 8
    this.autoDrain = options.autoDrain ?? true
    if (this.pending.uid !== this.uid) throw new Error('syncEngine: the pending store belongs to another account')
  }

  // ---------------------------------------------------------------- public

  get status(): SyncStatus {
    return this.current
  }

  /** Called with every status change. Returns the unsubscribe function. */
  subscribe(listener: (status: SyncStatus) => void): () => void {
    this.statusListeners.add(listener)
    return () => this.statusListeners.delete(listener)
  }

  /** Called with the IDs of items whose pending or committed state changed. */
  onChange(listener: (itemIds: string[]) => void): () => void {
    this.changeListeners.add(listener)
    return () => this.changeListeners.delete(listener)
  }

  /** Load the queue left by an earlier session and start draining it. */
  async start(): Promise<SyncStatus> {
    await this.loadQueue()
    return this.drain()
  }

  /** The operations staged on this device, in order. The repositories overlay them on what the catalog shows. */
  pendingOperations(): readonly PendingOperation[] {
    return this.queue
  }

  async loadQueue(): Promise<readonly PendingOperation[]> {
    if (!this.queueLoaded) {
      this.queue = await this.pending.list()
      this.queueLoaded = true
      this.setStatus({ pending: this.queue.length })
    }
    return this.queue
  }

  /**
   * Stage a change. Resolves once the change is durable on this device, with
   * its operation ID; upload continues in the background. A blocked or offline
   * engine still stages: the change waits in the queue.
   */
  async enqueue(mutations: Mutation[], objects?: { key: string; bytes: Uint8Array }[]): Promise<string> {
    if (this.disposed) throw new AccountChangedError()
    if (mutations.length === 0) throw new Error('syncEngine: an operation needs at least one mutation')
    if (mutations.length > MAX_MUTATIONS) {
      throw new Error(`syncEngine: an operation holds at most ${MAX_MUTATIONS} mutations`)
    }
    await this.loadQueue()
    const edit = mutations[0]
    if (this.fileMode && mutations.length === 1 && edit.kind === 'upsert' &&
        edit.itemType === 'entry' && edit.patch && edit.baseRev === null) {
      const previous = [...this.queue].reverse().find(op => touchedIds(op.mutations).includes(edit.id))
      const prior = previous?.mutations[0]
      if (previous?.mutations.length === 1 && prior?.kind === 'upsert') {
        mutations = [{ ...edit, baseRev: (prior.baseRev ?? 0) + 1 }]
      }
    }
    const operation = await this.pending.add({
      createdAtMs: this.now(),
      vaultId: this.vaultId,
      storageGeneration: this.storageGeneration,
      mutations,
      objects,
    })
    this.queue = [...this.queue, operation]
    this.setStatus({ pending: this.queue.length })
    this.emitChange(touchedIds(mutations))
    if (this.autoDrain) void this.drain().catch(() => {})
    return operation.operationId
  }

  /**
   * Resolves once the catalog has accepted a staged operation, with the
   * conflict notes of its commit. Resolves with null when the engine stops
   * first: the operation then commits in a later session, which nobody here
   * waits for. An operation that is no longer queued has been committed.
   */
  whenCommitted(operationId: string): Promise<ConflictNote[] | null> {
    if (this.disposed) return Promise.resolve(null)
    if (!this.queue.some((o) => o.operationId === operationId)) return Promise.resolve([])
    return new Promise((resolve) => {
      this.commitWaiters.set(operationId, [...(this.commitWaiters.get(operationId) ?? []), resolve])
    })
  }

  /** Run the queue until it is empty or something stops it. Concurrent calls share one run. */
  drain(): Promise<SyncStatus> {
    if (this.disposed) return Promise.resolve(this.current)
    if (this.running) {
      this.rerun = true
      return this.running
    }
    this.running = (async () => {
      do {
        this.rerun = false
        await this.pass()
      } while (this.rerun && !this.disposed)
      return this.current
    })().finally(() => {
      this.running = null
    })
    return this.running
  }

  /**
   * The account state was loaded again (after `stale_generation`, or a client
   * update). Clears a sticky block when the facts behind it changed.
   */
  resume(account: { storageGeneration: number; minFormatVersion: number }): Promise<SyncStatus> {
    this.storageGeneration = account.storageGeneration
    if (this.current.block !== 'rollback_detected' && this.current.block !== 'read_only_format') {
      this.setStatus({ phase: 'idle', block: null, detail: {} })
    }
    this.reconciled = false
    this.snapshot = null
    return this.drain()
  }

  /** The resolved vault head. Reads storage on first use; `fresh` reads it again. */
  async head(fresh = false): Promise<VaultSnapshot> {
    if (!fresh && this.snapshot) return this.snapshot
    return this.readHead()
  }

  /** Compare the vault head with the catalog head and submit what the catalog lacks. */
  async reconcile(): Promise<void> {
    const account = await this.catalog.getAccount()
    if (account.backend !== 'vault') throw new VaultUnavailableError()
    if (account.storageGeneration !== this.storageGeneration) {
      throw new StaleGenerationError(account.storageGeneration)
    }
    if (!!account.documentFormat !== this.metadataOnly ||
        (this.metadataOnly && (account.minFormatVersion !== 3 || account.vaultId !== this.vaultId || account.fileMode)))
      throw new ClientUpdateRequiredError(account.minFormatVersion)
    if (account.fileMode) {
      if (account.minFormatVersion !== 2 || account.vaultId !== this.vaultId || !this.catalog.saveFiles)
        throw new ClientUpdateRequiredError(account.minFormatVersion)
      if (account.writesPaused) throw new WritesPausedError()
      this.fileMode = true
      this.reconciled = true
      return
    }
    if (this.fileMode) throw new StaleGenerationError(account.storageGeneration)
    if (!this.metadataOnly && account.minFormatVersion > CLIENT_FORMAT_VERSION) {
      throw new ClientUpdateRequiredError(account.minFormatVersion)
    }
    // The pointer alone answers "is the catalog at the vault head". The whole
    // vault is read only when revisions have to be rebuilt.
    const pointerRevision = await this.peekRevision()
    if (account.headRevision > pointerRevision) {
      throw new RollbackError(
        `The catalog is at revision ${account.headRevision} but the pointer names revision ${pointerRevision}`,
        account.headRevision,
        pointerRevision,
      )
    }
    // A paused account accepts no write on any route. Checked here, before the
    // first object is uploaded, so a pause never leaves the vault ahead of the catalog.
    if (account.writesPaused && (this.queue.length > 0 || account.headRevision < pointerRevision)) {
      throw new WritesPausedError()
    }
    if (account.headRevision < pointerRevision) {
      const snap = await this.readHead()
      const replayed = await this.replay(account.headRevision + 1, snap.revision, snap)
      this.emitChange(replayed)
    }
    this.reconciled = true
  }

  /** Stop. Staged changes stay in the pending store for the next session of this account. */
  dispose(): void {
    this.disposed = true
    const waiting = [...this.commitWaiters.values()].flat()
    this.commitWaiters.clear()
    for (const resolve of waiting) resolve(null)
    this.statusListeners.clear()
    this.changeListeners.clear()
    this.opened.clear()
    this.snapshot = null
  }

  // ---------------------------------------------------------------- status

  private setStatus(patch: Partial<SyncStatus>): void {
    this.current = { ...this.current, ...patch }
    for (const listener of [...this.statusListeners]) listener(this.current)
  }

  private emitChange(itemIds: string[]): void {
    if (itemIds.length === 0) return
    for (const listener of [...this.changeListeners]) listener(itemIds)
  }

  private addNotes(notes: ConflictNote[] | undefined): void {
    if (!notes || notes.length === 0) return
    const known = new Set(this.current.notes.map((n) => `${n.kind}|${n.itemId}|${n.newItemId ?? ''}`))
    const fresh = notes.filter((n) => n.kind !== 'dropped' && !known.has(`${n.kind}|${n.itemId}|${n.newItemId ?? ''}`))
    if (fresh.length > 0) this.setStatus({ notes: [...this.current.notes, ...fresh] })
  }

  private fail(err: unknown): void {
    if (this.disposed || err instanceof AccountChangedError) return
    let failure: unknown = err
    // The object URL route refuses writes with the same codes as the commit route.
    if (err instanceof ObjectUrlError && [409, 423, 426, 502, 503, 504].includes(err.status)) {
      failure = catalogErrorFor(err.status, { error: err.message })
    }
    const block = (kind: SyncBlock, detail: SyncStatus['detail'] = {}) =>
      this.setStatus({ phase: 'blocked', block: kind, detail })
    if (failure instanceof StaleGenerationError) block('stale_generation', { storageGeneration: failure.storageGeneration })
    else if (failure instanceof WritesPausedError) block('writes_paused')
    else if (failure instanceof ClientUpdateRequiredError) {
      block('client_update_required', { minFormatVersion: failure.minFormatVersion })
    } else if (failure instanceof UnsupportedFormatVersionError) block('read_only_format')
    else if (failure instanceof RollbackError) block('rollback_detected', { message: failure.message })
    else if (failure instanceof VaultLockedError) block('locked')
    else if (
      failure instanceof VaultUnavailableError ||
      failure instanceof CatalogNetworkError ||
      failure instanceof TypeError ||
      (failure instanceof ObjectUrlError && failure.status >= 500) ||
      (failure instanceof VaultStorageError && (failure.status === 0 || failure.status >= 500)) ||
      (failure instanceof CatalogError && failure.status >= 500)
    ) {
      this.setStatus({ phase: 'offline', block: null, detail: { message: (failure as Error).message } })
    } else {
      this.setStatus({
        phase: 'error',
        block: null,
        detail: { message: failure instanceof Error ? failure.message : String(failure) },
      })
    }
  }

  // ---------------------------------------------------------------- one pass

  private async pass(): Promise<void> {
    if (this.current.block && STICKY.has(this.current.block)) return
    this.setStatus({ phase: 'syncing', block: null, detail: {} })
    try {
      this.queue = await this.pending.list()
      this.queueLoaded = true
      this.setStatus({ pending: this.queue.length })
      // With work to do, the account is asked again every pass: generation, pause and
      // required client version are checked before anything is written.
      if (!this.reconciled || (!this.fileMode && this.queue.length > 0)) await this.reconcile()
      const conflicts = new Set<string>()
      for (const operation of [...this.queue]) {
        if (this.disposed) return
        const ids = touchedIds(operation.mutations)
        if (ids.some(id => conflicts.has(id))) {
          ids.forEach(id => conflicts.add(id))
          continue
        }
        try {
          await this.process(operation)
        } catch (err) {
          if (!this.fileMode || !(err instanceof CatalogError) || err.code !== 'item_conflict') throw err
          ids.forEach(id => conflicts.add(id))
        }
      }
      if (conflicts.size) throw new CatalogError(409, 'item_conflict',
        'This item changed on another device. Your local edit is still saved here.')
      if (!this.disposed) this.setStatus({ phase: 'idle', block: null, detail: {} })
    } catch (err) {
      // Whatever went wrong, the next pass compares vault and catalog again.
      this.reconciled = false
      this.fail(err)
    }
  }

  private async publishFiles(op: PendingOperation): Promise<void> {
    if (!this.catalog.saveFiles || op.state !== 'staged' || op.storageGeneration !== this.storageGeneration) {
      throw new StaleGenerationError(this.storageGeneration)
    }
    const dek = this.dek()
    const state = emptyState()
    const versions = new Map<string, number>()
    const read = async (ids: string[]) => {
      if (!ids.length) return
      const refs = await this.catalog.items(ids)
      const keys = [...new Set(refs.map(r => r.segmentKey))]
      const objects = this.store.getMany ? await this.store.getMany(keys) : await Promise.all(keys.map(k => this.store.get(k)))
      for (const ref of refs) {
        const object = objects[keys.indexOf(ref.segmentKey)]
        if (!object) throw new MissingObjectError(ref.segmentKey)
        const records = await openRecordObject(dek, this.vaultId, ref.segmentKey, object.bytes)
        const row = records.find(r => r.id === ref.itemId && r.rev === ref.revision)
        if (!row) throw new Error('Catalog and item disagree')
        versions.set(row.id, row.rev)
        applyRecords(state, [row])
      }
    }
    let drafts: RecordDraft[]
    const edit = op.mutations[0]
    if (op.mutations.length === 1 && edit?.kind === 'upsert' && edit.itemType === 'entry' &&
        (edit.baseRev !== null || !edit.patch)) {
      versions.set(edit.id, edit.baseRev ?? 0)
      drafts = [edit.result]
    } else {
      await read(touchedIds(op.mutations))
      const children: string[] = []
      for (const row of state.latest.values()) {
        if (!isConversation(row)) continue
        for (let i = 0; i < row.batchCount; i++) children.push(messagesBatchId(row.id, i))
        children.push(chunkMapId(row.id))
      }
      await read(children)
      const plan = await planRebase(state, Math.max(0, ...versions.values()), op.operationId, op.mutations)
      if (plan.notes.some(n => n.newItemId)) throw new CatalogError(409, 'item_conflict')
      drafts = plan.records
    }
    const files = await Promise.all(drafts.map(async draft => {
      const base = versions.get(draft.id) ?? 0
      const record = parseRecord({ ...draft, rev: base + 1 })
      const digest = await sha256Hex(utf8(record.id))
      const envelope = await sealField(dek, JSON.stringify(record), ['item', this.vaultId, digest, record.rev].join('|'))
      return { base, row: deltaRow(record, ''), envelope }
    }))
    if (files.length) {
      for (const obj of op.objects ?? []) {
        try { await this.store.put(obj.key, obj.bytes, { ifNoneMatch: '*' }) }
        catch (err) {
          const prior = await this.store.get(obj.key)
          if (!prior || await sha256Hex(prior.bytes) !== await sha256Hex(obj.bytes)) throw err
        }
      }
      await this.catalog.saveFiles({ operationId: op.operationId, storageGeneration: this.storageGeneration,
        vaultId: this.vaultId, files })
    }
    await this.finish(await this.pending.update(op.operationId, { state: 'catalogCommitted' }))
  }

  private async process(operation: PendingOperation): Promise<void> {
    let op = operation
    if (op.vaultId !== this.vaultId) {
      // Staged for a vault this account no longer has. It is kept, and never written into another vault.
      throw new StaleGenerationError(this.storageGeneration)
    }
    if (this.fileMode && op.state !== 'catalogCommitted') return this.publishFiles(op)
    if (op.state === 'staged' || op.state === 'objectsUploaded') {
      const next = await this.commitToVault(op)
      if (!next) return
      op = next
    } else if (op.state === 'pointerCommitted' && op.committed?.storageGeneration !== this.storageGeneration) {
      // Committed to a vault of another storage generation. Never replay that here.
      throw new StaleGenerationError(this.storageGeneration)
    }
    if (op.state === 'pointerCommitted') {
      await this.sendRevision(op.operationId, op.committed!)
      op = await this.pending.update(op.operationId, { state: 'catalogCommitted' })
    }
    await this.finish(op)
  }

  private async finish(op: PendingOperation): Promise<void> {
    await this.pending.complete(op.operationId)
    this.queue = this.queue.filter((o) => o.operationId !== op.operationId)
    this.addNotes(op.notes)
    this.setStatus({ pending: this.queue.length })
    const ids = new Set(touchedIds(op.mutations))
    for (const row of op.committed?.delta ?? []) ids.add(row.itemId)
    this.emitChange([...ids])
    const waiting = this.commitWaiters.get(op.operationId) ?? []
    this.commitWaiters.delete(op.operationId)
    for (const resolve of waiting) resolve(op.notes ?? [])
  }

  // ---------------------------------------------------------------- steps 1 and 2

  private async readHead(): Promise<VaultSnapshot> {
    const dek = this.dek()
    if (!this.lastSeen) this.lastSeen = (await this.pending.getMeta<LastSeen>(LAST_SEEN)) ?? null
    const snap = await readVault(this.store, dek, this.lastSeen ? { lastSeen: this.lastSeen } : {})
    if (snap.header.vaultId !== this.vaultId) {
      throw new CatalogError(409, 'vault_mismatch', 'Storage holds a different vault than the account names')
    }
    await this.accept(snap)
    return snap
  }

  /** The revision the pointer in storage names, refused when older than one already seen. */
  private async peekRevision(): Promise<number> {
    const dek = this.dek()
    if (!this.header) {
      const header = await readHeader(this.store)
      await verifyKeyCheck(dek, header)
      this.header = header
    }
    if (!this.lastSeen) this.lastSeen = (await this.pending.getMeta<LastSeen>(LAST_SEEN)) ?? null
    const stored = await this.store.get(POINTER_KEY)
    const revision = stored ? (await openPointer(dek, stored.bytes, this.header)).revision : 0
    if (this.lastSeen && revision < this.lastSeen.revision) {
      throw new RollbackError(
        `The pointer names revision ${revision}, older than revision ${this.lastSeen.revision} seen before`,
        this.lastSeen.revision,
        revision,
      )
    }
    return revision
  }

  private async accept(snap: VaultSnapshot): Promise<void> {
    this.snapshot = snap
    if (!snap.pointer) return
    const seen: LastSeen = {
      revision: snap.revision,
      storageGeneration: snap.storageGeneration,
      manifestSha256: snap.pointer.manifestSha256,
    }
    if (!this.lastSeen || this.lastSeen.revision !== seen.revision || this.lastSeen.manifestSha256 !== seen.manifestSha256) {
      this.lastSeen = seen
      await this.pending.setMeta(LAST_SEEN, seen)
    }
  }

  /** Whether the pointer write this operation last attempted is part of the head. */
  private landed(snap: VaultSnapshot, op: PendingOperation): boolean {
    const attempt = op.attempt
    if (!attempt || !snap.manifest || snap.revision < attempt.revision) return false
    if (snap.revision === attempt.revision) return snap.manifest.operationId === op.operationId
    const checkpointRevision = snap.manifest.checkpoint?.revision ?? 0
    if (checkpointRevision < attempt.revision) {
      // Segments of that revision are still listed. Ours have random names.
      return snap.manifest.segments.some(
        (s) => s.firstRevision === attempt.revision && attempt.segmentKeys.includes(s.key),
      )
    }
    // Folded into a checkpoint: look for a record of that revision that is ours.
    return attempt.records.some((draft) => {
      const held = snap.state.latest.get(draft.id)
      return !!held && held.rev === attempt.revision && sameDraft(held, draft)
    })
  }

  /** Steps 1 and 2. Returns the operation in `pointerCommitted`, or null when it needed no write. */
  private async commitToVault(operation: PendingOperation): Promise<PendingOperation | null> {
    let op = operation
    const dek = this.dek()
    // An attempt whose outcome is unknown is settled against a fresh head first.
    let snap = op.state === 'objectsUploaded' ? await this.readHead() : await this.head()
    for (let round = 0; round < this.maxRebase; round++) {
      if (op.attempt && this.landed(snap, op)) return this.markPointerCommitted(op, snap, op.attempt.revision)

      const plan = await planRebase(snap.state, snap.revision, op.operationId, op.mutations)
      if (plan.records.length === 0) {
        // The head already holds everything this operation wanted.
        op = await this.pending.update(op.operationId, { state: 'catalogCommitted', notes: plan.notes })
        await this.finish(op)
        return null
      }
      if (plan.records.length > MAX_DELTA_ROWS) {
        throw new Error(`syncEngine: one operation produced more than ${MAX_DELTA_ROWS} records`)
      }

      const revision = snap.revision + 1
      const earlier = op.attempt && op.attempt.revision === revision ? op.attempt.segmentKeys : []
      const stepStore = new StepStore(this.store, async (segmentKeys) => {
        // Recorded before the pointer request leaves, so a lost response can be settled later.
        op = await this.pending.update(op.operationId, {
          state: 'objectsUploaded',
          attempt: {
            baseRevision: snap.revision,
            revision,
            manifestKey: manifestKey(revision, op.operationId),
            segmentKeys: [...new Set([...earlier, ...segmentKeys])],
            records: plan.records,
            notes: plan.notes,
          },
        })
      })
      const result = await commit(stepStore, dek, snap, {
        records: plan.records,
        operationId: op.operationId,
        deviceId: this.deviceId,
        committedAtMs: this.now(),
        objects: op.objects,
        storageGeneration: this.storageGeneration,
      })
      if (result.status === 'committed') {
        await this.accept(result.snapshot)
        return this.markPointerCommitted(op, result.snapshot, revision)
      }
      // Another writer replaced the pointer first. Read the new head and rebase.
      snap = await this.readHead()
    }
    throw new CatalogNetworkError('The vault head kept moving; the change stays queued')
  }

  private async markPointerCommitted(
    op: PendingOperation,
    snap: VaultSnapshot,
    revision: number,
  ): Promise<PendingOperation> {
    let key: string
    let sha256: string
    if (snap.revision === revision && snap.pointer) {
      key = snap.pointer.manifestKey
      sha256 = snap.pointer.manifestSha256
    } else {
      key = manifestKey(revision, op.operationId)
      const stored = await this.store.get(key)
      if (!stored) throw new MissingObjectError(key)
      sha256 = await sha256Hex(stored.bytes)
    }
    const committed: CommittedRevision = {
      storageGeneration: snap.storageGeneration,
      expectedPredecessor: revision - 1,
      revision,
      manifestKey: key,
      manifestSha256: sha256,
      delta: await this.deltaForRevision(snap, revision),
    }
    const next = await this.pending.update(op.operationId, {
      state: 'pointerCommitted',
      committed,
      notes: op.attempt?.notes ?? [],
    })
    this.queue = this.queue.map((o) => (o.operationId === next.operationId ? next : o))
    this.addNotes(next.notes)
    return next
  }

  // ---------------------------------------------------------------- step 3 and replay

  private async recordsOf(key: string, expectedSha256?: string): Promise<VaultRecord[]> {
    const cached = this.opened.get(key)
    if (cached) return cached
    const stored = await this.store.get(key)
    if (!stored) throw new MissingObjectError(key)
    const records = await openRecordObject(this.dek(), this.vaultId, key, stored.bytes, expectedSha256)
    if (this.opened.size >= 16) this.opened.delete(this.opened.keys().next().value as string)
    this.opened.set(key, records)
    return records
  }

  /** The catalog rows of one revision, rebuilt from the vault. */
  private async deltaForRevision(snap: VaultSnapshot, revision: number): Promise<DeltaRow[]> {
    const rows = new Map<string, DeltaRow>()
    if (!snap.manifest) return []
    const checkpoint = snap.manifest.checkpoint
    if (checkpoint && checkpoint.revision >= revision) {
      // Only the records that are still the latest survive in a checkpoint. A
      // superseded one is covered by the row of the revision that replaced it.
      for (const record of snap.state.latest.values()) {
        if (record.rev === revision) rows.set(record.id, deltaRow(record, checkpoint.key))
      }
    }
    for (const segment of snap.manifest.segments) {
      if (segment.firstRevision > revision || segment.lastRevision < revision) continue
      for (const record of await this.recordsOf(segment.key, segment.sha256)) {
        if (record.rev === revision) rows.set(record.id, deltaRow(record, segment.key))
      }
    }
    return [...rows.values()]
  }

  private async sendRevision(operationId: string, committed: CommittedRevision): Promise<void> {
    const request: CommitRequest = { operationId, ...committed }
    for (let round = 0; round < 3; round++) {
      try {
        await this.catalog.commitRevision(request)
        return
      } catch (err) {
        if (!(err instanceof PredecessorMismatchError)) throw err
        // The catalog already holds this revision: another client replayed it.
        if (err.headRevision >= committed.revision) return
        // The catalog is behind: an earlier revision never reached it. Rebuild it from the vault.
        const snap = await this.head(!this.snapshot || this.snapshot.revision < committed.revision)
        await this.replay(err.headRevision + 1, committed.revision - 1, snap)
      }
    }
    throw new CatalogNetworkError('The catalog could not be brought up to the vault head')
  }

  /**
   * Submit revisions `from..to` to the catalog, in order, from what the vault
   * holds. Returns the IDs of the items named.
   *
   * A revision's own operation ID and manifest hash are known for the head
   * (from the pointer and its manifest) and for revisions this device wrote
   * (from the pending store). For any other revision they cannot be read back:
   * storage has no list operation and the manifest key contains the operation
   * ID. Such a revision is submitted under an operation ID derived from the
   * vault, generation and revision, so two clients replaying it agree, with the
   * manifest key prefix of the revision and the hash the next manifest recorded
   * when that is the head (`unknown` otherwise).
   */
  private async replay(from: number, to: number, snap: VaultSnapshot): Promise<string[]> {
    const touched = new Set<string>()
    for (let revision = from; revision <= to; revision++) {
      const delta = await this.deltaForRevision(snap, revision)
      const own = this.queue.find((o) => o.committed?.revision === revision && o.committed.storageGeneration === snap.storageGeneration)
      let request: CommitRequest
      if (own?.committed) {
        request = { operationId: own.operationId, ...own.committed }
      } else if (revision === snap.revision && snap.pointer && snap.manifest) {
        const headOperation = snap.manifest.operationId
        request = {
          // The API takes a UUID. Every Argo client uses one; anything else is mapped to a stable UUID.
          operationId: /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(headOperation)
            ? headOperation
            : await derivedUuid(`argo-vault-replay|${this.vaultId}|${snap.storageGeneration}|${revision}`),
          storageGeneration: snap.storageGeneration,
          expectedPredecessor: revision - 1,
          revision,
          manifestKey: snap.pointer.manifestKey,
          manifestSha256: snap.pointer.manifestSha256,
          delta,
        }
      } else {
        request = {
          operationId: await derivedUuid(`argo-vault-replay|${this.vaultId}|${snap.storageGeneration}|${revision}`),
          storageGeneration: snap.storageGeneration,
          expectedPredecessor: revision - 1,
          revision,
          manifestKey: `${manifestRevisionPrefix(revision)}unknown`,
          manifestSha256:
            revision === snap.revision - 1 && snap.manifest?.previous
              ? snap.manifest.previous.manifestSha256
              : 'unknown',
          delta,
        }
      }
      try {
        await this.catalog.commitRevision(request)
      } catch (err) {
        // Another client submitted it in the meantime.
        if (!(err instanceof PredecessorMismatchError) || err.headRevision < revision) throw err
      }
      for (const row of delta) touched.add(row.itemId)
    }
    return [...touched]
  }
}

/** The item IDs an operation's mutations name. */
export function touchedIds(mutations: readonly Mutation[]): string[] {
  const ids = new Set<string>()
  for (const m of mutations) ids.add(m.kind === 'appendMessages' ? m.conversationId : m.id)
  return [...ids]
}
