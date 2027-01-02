import { fileLinks, type FileFilter } from './fileIndex'
import { fileRequest, fileVersion, hash, type FileWriter } from './itemFiles'
import { randomUUID } from 'node:crypto'
import type { Pool, PoolClient } from 'pg'

// Catalog store for the portable journal vault.
//
// The catalog is the server's small plaintext index of a user's encrypted vault:
// account state, the revision log and one row per item (type, dates, object keys).
// It holds no title, text or envelope. The vault pointer is already committed in
// object storage before a commit reaches this store, so the store validates
// ordering and ownership only, never content.
//
// Two implementations share this interface and one behavioural test suite:
// SqlCatalogStore (Postgres, below) and MemoryCatalogStore (catalogStore.memory.ts).
// The uid passed to every method is the authenticated owner, never a body field.

// ---------------------------------------------------------------- types

export type VaultBackend = 'firestore' | 'vault'
export type MigrationState =
  | 'none' | 'copying' | 'verifying' | 'fenced' | 'switched' | 'rolled_back' | 'failed'
export type StorageKind = 'argo_s3' | 'user_s3'
export type TimelineType = 'entry' | 'conversation'
export type JsonObject = Record<string, unknown>

export interface AccountState {
  fileMode?: boolean
  documentFormat?: 'argo-md/1'
  uid: string
  backend: VaultBackend
  migrationState: MigrationState
  storageGeneration: number
  storageKind: StorageKind | null
  vaultId: string | null
  headRevision: number
  headManifestSha256: string | null
  writesPaused: boolean
  minFormatVersion: number
  firstVaultWriteAtMs: number | null
}

export interface DeltaItem {
  itemId: string
  itemType: string
  parentId?: string | null
  entryType?: string | null
  createdAtMs: number
  updatedAtMs: number
  deleted: boolean
  segmentKey: string
  refs?: string[]
  flags?: JsonObject
}

export interface CatalogItem {
  itemId: string
  itemType: string
  parentId: string | null
  entryType: string | null
  createdAtMs: number
  updatedAtMs: number
  revision: number
  deleted: boolean
  segmentKey: string
  refs: string[]
  flags: JsonObject
}

export interface CommitInput {
  operationId: string
  storageGeneration: number
  expectedPredecessor: number
  revision: number
  manifestKey: string
  manifestSha256: string
  deviceId: string
  formatVersion: number
  /**
   * The migrator's run. While the account is fenced, a commit is accepted only
   * when it names the run that holds the fence. Ignored when writes are not paused.
   */
  migrationRunId?: string
  delta: DeltaItem[]
}

export interface CommitResult {
  pointerEtag?: string
  committed: true
  revision: number
  cursor: number
  replayed: boolean
}

export interface WriteGuard {
  storageGeneration: number
  formatVersion: number
  /** See CommitInput.migrationRunId. */
  migrationRunId?: string
}

export interface ChangesQuery {
  after: number
  limit?: number
}

export interface ChangesPage {
  items: CatalogItem[]
  cursor: number
  headRevision: number
  hasMore: boolean
}

export interface TimelineCursor {
  createdAtMs: number
  itemId: string
}

export interface TimelineQuery {
  activity?: boolean
  type: TimelineType
  limit?: number
  before?: TimelineCursor
}

export interface TimelinePage {
  refs: CatalogItem[]
  next: TimelineCursor | null
  headRevision: number
}

export interface MigrationRun {
  runId: string
  state: MigrationState
  checkpoint: JsonObject
  sourceCounts: JsonObject | null
  vaultCounts: JsonObject | null
  error: string | null
}

export interface MigrationCounts {
  source: JsonObject
  vault: JsonObject
}

export interface MigrationResult {
  account: AccountState
  run: MigrationRun
}

export interface RollbackResult extends MigrationResult {
  reconcileRequired: boolean
}

export interface CatalogStore {
  /** Account row, or null when the user has none (still on Firestore). */
  getAccount(uid: string): Promise<AccountState | null>
  /**
   * Write gate for every mutating vault route: generation, pause, client format.
   * A guard naming the fenced migration run passes the pause of that fence.
   */
  assertWritable(uid: string, guard: WriteGuard): Promise<AccountState>
  /**
   * Transactional, idempotent commit of one revision and its catalog delta.
   * A commit made through a fence (input.migrationRunId) clears the run's counts,
   * so the switch needs counts recorded after the last commit.
   */
  commitRevision(uid: string, input: CommitInput, publish?: (account: AccountState) => Promise<string>): Promise<CommitResult>
  /** Items changed after a cursor, ordered by (revision, itemId). Never splits a revision. */
  listChanges(uid: string, query: ChangesQuery): Promise<ChangesPage>
  /** Live items of one type, newest first by (createdAtMs, itemId). At most 20 per page. */
  listTimeline(uid: string, query: TimelineQuery): Promise<TimelinePage>
  /** Live items by ID (at most 100), for search hits. Order is not guaranteed. */
  getItems(uid: string, itemIds: string[]): Promise<CatalogItem[]>

  getMigrationRun(uid: string, runId: string): Promise<MigrationRun | null>
  startMigration(uid: string, runId: string): Promise<MigrationResult>
  checkpointMigration(uid: string, runId: string, checkpoint: JsonObject): Promise<MigrationResult>
  recordMigrationCounts(uid: string, runId: string, counts: MigrationCounts): Promise<MigrationResult>
  fenceMigration(uid: string, runId: string): Promise<MigrationResult>
  switchMigration(uid: string, runId: string, options: { storageKind: StorageKind }): Promise<MigrationResult>
  rollbackMigration(uid: string, runId: string): Promise<RollbackResult>
  failMigration(uid: string, runId: string, error: string): Promise<MigrationResult>

  /** Pause or resume writes outside a migration run (provider switch, reconcile). */
  setWritesPaused(uid: string, paused: boolean): Promise<AccountState>
  /** Move to the next storage generation so writers on the old one are rejected. */
  advanceStorageGeneration(
    uid: string,
    input: { expectedGeneration: number; storageKind: StorageKind },
  ): Promise<AccountState>
}

// ---------------------------------------------------------------- errors

export type CatalogErrorCode =
  | 'item_conflict' | 'predecessor_mismatch' | 'stale_generation' | 'writes_paused' | 'client_update_required'
  | 'account_not_found' | 'invalid_request' | 'migration_run_not_found' | 'migration_state'
  | 'migration_counts' | 'vault_unavailable'

export class CatalogError extends Error {
  constructor(public readonly code: CatalogErrorCode, message: string) {
    super(message)
    this.name = new.target.name
  }
}

/** The catalog head is not the predecessor the writer expected. HTTP 409. */
export class PredecessorMismatchError extends CatalogError {
  constructor(public readonly headRevision: number) {
    super('predecessor_mismatch', `catalog head is ${headRevision}`)
  }
}

/** The writer is on another storage generation. HTTP 409. */
export class StaleGenerationError extends CatalogError {
  constructor(public readonly storageGeneration: number) {
    super('stale_generation', `current storage generation is ${storageGeneration}`)
  }
}

/** Writes are paused or fenced (migration, provider switch, rollback). HTTP 423. */
export class WritesPausedError extends CatalogError {
  constructor() {
    super('writes_paused', 'writes are paused for this account')
  }
}

/** The client's vault format is older than the account allows. HTTP 426. */
export class ClientUpdateRequiredError extends CatalogError {
  constructor(public readonly minFormatVersion: number) {
    super('client_update_required', `minimum vault format is ${minFormatVersion}`)
  }
}

/** A write for a user who has no account row. */
export class AccountNotFoundError extends CatalogError {
  constructor() {
    super('account_not_found', 'no vault account for this user')
  }
}

/** Malformed input (bad UUID, too many rows, duplicate item, bad cursor). HTTP 400. */
export class CatalogValidationError extends CatalogError {
  constructor(message: string) {
    super('invalid_request', message)
  }
}

export class MigrationRunNotFoundError extends CatalogError {
  constructor() {
    super('migration_run_not_found', 'no such migration run')
  }
}

/** The action is not allowed in the run's or the account's current state. */
export class MigrationStateError extends CatalogError {
  constructor(public readonly state: MigrationState, action: string) {
    super('migration_state', `${action} is not allowed in state ${state}`)
  }
}

/** Switch refused: counts were not recorded after the fence, or they differ. */
export class MigrationCountsError extends CatalogError {
  constructor(public readonly reason: 'missing' | 'mismatch') {
    super('migration_counts', `source and vault counts: ${reason}`)
  }
}

/** The database could not be reached. HTTP 503. Never crashes the process. */
export class CatalogUnavailableError extends CatalogError {
  constructor(message = 'catalog database is unavailable') {
    super('vault_unavailable', message)
  }
}

// ---------------------------------------------------------------- shared rules
// Pure functions used by both implementations, so the commit and migration rules
// exist once.

export const MAX_DELTA_ITEMS = 500
export const DEFAULT_CHANGES_LIMIT = 200
export const MAX_CHANGES_LIMIT = 500
export const TIMELINE_PAGE_SIZE = 20
export const MAX_ITEM_IDS = 100

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
const MAX_EPOCH_MS = 8_640_000_000_000_000

function isCount(n: unknown): n is number {
  return typeof n === 'number' && Number.isSafeInteger(n) && n >= 0
}

function isPlainObject(v: unknown): v is JsonObject {
  return typeof v === 'object' && v !== null && !Array.isArray(v)
}

export function assertUid(uid: string): void {
  if (typeof uid !== 'string' || uid.length === 0) throw new CatalogValidationError('uid is required')
}

export function assertUuid(value: string, field: string): void {
  if (typeof value !== 'string' || !UUID_RE.test(value)) {
    throw new CatalogValidationError(`${field} must be a UUID`)
  }
}

/** Byte order of the UTF-8 encoding: the same order as the "C" collation in Postgres. */
export function compareItemIds(a: string, b: string): number {
  return Buffer.compare(Buffer.from(a, 'utf8'), Buffer.from(b, 'utf8'))
}

/** Validates a commit and returns its delta with defaults filled in. */
export function normalizeCommit(input: CommitInput, revision = input.revision): CatalogItem[] {
  assertUuid(input.operationId, 'operationId')
  guardRunId(input)
  for (const field of ['storageGeneration', 'expectedPredecessor', 'revision', 'formatVersion'] as const) {
    if (!isCount(input[field])) throw new CatalogValidationError(`${field} must be a non-negative integer`)
  }
  for (const field of ['manifestKey', 'manifestSha256', 'deviceId'] as const) {
    if (typeof input[field] !== 'string' || input[field].length === 0) {
      throw new CatalogValidationError(`${field} is required`)
    }
  }
  if (!Array.isArray(input.delta)) throw new CatalogValidationError('delta must be an array')
  if (input.delta.length > MAX_DELTA_ITEMS) {
    throw new CatalogValidationError(`delta holds more than ${MAX_DELTA_ITEMS} rows`)
  }
  const seen = new Set<string>()
  return input.delta.map((d) => {
    for (const field of ['itemId', 'itemType', 'segmentKey'] as const) {
      if (typeof d?.[field] !== 'string' || d[field].length === 0) {
        throw new CatalogValidationError(`delta.${field} is required`)
      }
    }
    if (seen.has(d.itemId)) throw new CatalogValidationError(`delta repeats item ${d.itemId}`)
    seen.add(d.itemId)
    for (const field of ['createdAtMs', 'updatedAtMs'] as const) {
      if (!isCount(d[field]) || d[field] > MAX_EPOCH_MS) {
        throw new CatalogValidationError(`delta.${field} must be epoch milliseconds`)
      }
    }
    if (typeof d.deleted !== 'boolean') throw new CatalogValidationError('delta.deleted must be a boolean')
    const refs = d.refs ?? []
    if (!Array.isArray(refs) || refs.some((r) => typeof r !== 'string')) {
      throw new CatalogValidationError('delta.refs must be an array of strings')
    }
    const flags = d.flags ?? {}
    if (!isPlainObject(flags)) throw new CatalogValidationError('delta.flags must be an object')
    const links = fileLinks.optional().safeParse(flags.links)
    if (!links.success) throw new CatalogValidationError('Invalid file links')
    return {
      itemId: d.itemId,
      itemType: d.itemType,
      parentId: d.parentId ?? null,
      entryType: d.entryType ?? null,
      createdAtMs: d.createdAtMs,
      updatedAtMs: d.updatedAtMs,
      revision,
      deleted: d.deleted,
      segmentKey: d.segmentKey,
      refs: [...refs],
      flags: { ...flags, ...(links.data && { links: links.data }) },
    }
  })
}

/** The run a guard names, lower-cased, or null. Throws on a value that is not a UUID. */
export function guardRunId(guard: { migrationRunId?: string }): string | null {
  if (guard.migrationRunId === undefined || guard.migrationRunId === null) return null
  assertUuid(guard.migrationRunId, 'migrationRunId')
  return guard.migrationRunId.toLowerCase()
}

/**
 * True when the write goes through a migration fence: the account is fenced and
 * `run` (the run the guard names, loaded for this uid) is the one in the fenced
 * state. This is the migrator copying the last changes; any other writer on a
 * paused account is refused.
 */
export function writesThroughFence(account: AccountState, run: MigrationRun | null): boolean {
  return account.writesPaused && account.migrationState === 'fenced' && run?.state === 'fenced'
}

/**
 * Generation, pause and client format, in the order a writer should react to them.
 * `run` is the migration run named by guard.migrationRunId, or null.
 */
export function checkWritable(
  account: AccountState | null, guard: WriteGuard, run: MigrationRun | null = null,
): AccountState {
  if (!account) throw new AccountNotFoundError()
  if (!isCount(guard.storageGeneration) || !isCount(guard.formatVersion)) {
    throw new CatalogValidationError('storageGeneration and formatVersion must be non-negative integers')
  }
  if (guard.storageGeneration !== account.storageGeneration) {
    throw new StaleGenerationError(account.storageGeneration)
  }
  if (account.writesPaused && !writesThroughFence(account, run)) throw new WritesPausedError()
  if ((account.documentFormat && guard.formatVersion !== 3) || guard.formatVersion < account.minFormatVersion) {
    throw new ClientUpdateRequiredError(account.minFormatVersion)
  }
  return account
}

/**
 * The commit gate. The revision must extend the head by exactly one, so a stale
 * delta is refused and the cursor only ever moves forward.
 */
export function checkCommit(
  account: AccountState | null, input: CommitInput, run: MigrationRun | null = null,
): AccountState {
  const ok = checkWritable(account, input, run)
  // The metadata catalog can still advance for reports, memories and settings.
  // Journal documents have independent conditional heads, never catalog deltas.
  if (ok.documentFormat && (!input.delta.length || input.delta.some(row =>
    !['profile', 'preferences', 'memory', 'report', 'state'].includes(row.itemType)))) {
    throw new ClientUpdateRequiredError(3)
  }
  if (input.expectedPredecessor !== ok.headRevision || input.revision !== ok.headRevision + 1) {
    throw new PredecessorMismatchError(ok.headRevision)
  }
  return ok
}

export function clampChangesLimit(query: ChangesQuery): number {
  if (!isCount(query.after)) throw new CatalogValidationError('after must be a non-negative integer')
  const limit = query.limit ?? DEFAULT_CHANGES_LIMIT
  if (!isCount(limit) || limit < 1) throw new CatalogValidationError('limit must be a positive integer')
  return Math.min(limit, MAX_CHANGES_LIMIT)
}

export function clampTimelineLimit(query: TimelineQuery): number {
  if (query.type !== 'entry' && query.type !== 'conversation') {
    throw new CatalogValidationError('type must be entry or conversation')
  }
  if (query.before !== undefined) {
    const b = query.before
    if (!isCount(b?.createdAtMs) || b.createdAtMs > MAX_EPOCH_MS || typeof b.itemId !== 'string') {
      throw new CatalogValidationError('before must be <createdAtMs>.<itemId>')
    }
  }
  const limit = query.limit ?? TIMELINE_PAGE_SIZE
  if (!isCount(limit) || limit < 1) throw new CatalogValidationError('limit must be a positive integer')
  return Math.min(limit, TIMELINE_PAGE_SIZE)
}

export function assertItemIds(itemIds: string[]): void {
  if (!Array.isArray(itemIds) || itemIds.some((id) => typeof id !== 'string')) {
    throw new CatalogValidationError('ids must be strings')
  }
  if (itemIds.length > MAX_ITEM_IDS) throw new CatalogValidationError(`at most ${MAX_ITEM_IDS} ids`)
}

/**
 * Builds one changes page from rows already ordered by (revision, itemId).
 * `rows` holds up to limit + 1 rows after the cursor. When the page would cut a
 * revision in half, the page stops before that revision. `wholeRevision` loads
 * every row of one revision for the case where a single revision exceeds the limit.
 */
export async function buildChangesPage(
  rows: CatalogItem[],
  limit: number,
  after: number,
  headRevision: number,
  wholeRevision: (revision: number) => Promise<CatalogItem[]>,
): Promise<ChangesPage> {
  if (rows.length <= limit) {
    // Everything after the cursor fits. The cursor never moves backwards, even
    // when the caller is ahead of a catalog that still has revisions to replay.
    return { items: rows, cursor: Math.max(after, headRevision), headRevision, hasMore: false }
  }
  const cutRevision = rows[limit].revision
  let items = rows.filter((r) => r.revision < cutRevision)
  let cursor = cutRevision - 1
  if (items.length === 0) {
    items = await wholeRevision(cutRevision)
    cursor = cutRevision
  }
  return { items, cursor, headRevision, hasMore: cursor < headRevision }
}

export function newAccount(uid: string): AccountState {
  return {
    uid,
    backend: 'firestore',
    migrationState: 'none',
    storageGeneration: 0,
    storageKind: null,
    vaultId: null,
    headRevision: 0,
    headManifestSha256: null,
    writesPaused: false,
    minFormatVersion: 1,
    firstVaultWriteAtMs: null,
  }
}

function sameJson(a: unknown, b: unknown): boolean {
  if (isPlainObject(a) && isPlainObject(b)) {
    const ka = Object.keys(a).sort()
    const kb = Object.keys(b).sort()
    return ka.length === kb.length && ka.every((k, i) => k === kb[i] && sameJson(a[k], b[k]))
  }
  if (Array.isArray(a) && Array.isArray(b)) {
    return a.length === b.length && a.every((v, i) => sameJson(v, b[i]))
  }
  return a === b
}

/** Next account state for a storage generation change, or a typed refusal. */
export function planGeneration(
  account: AccountState | null,
  input: { expectedGeneration: number; storageKind: StorageKind },
): AccountState {
  if (!account) throw new AccountNotFoundError()
  if (input.storageKind !== 'argo_s3' && input.storageKind !== 'user_s3') {
    throw new CatalogValidationError('storageKind must be argo_s3 or user_s3')
  }
  if (account.storageGeneration !== input.expectedGeneration) {
    throw new StaleGenerationError(account.storageGeneration)
  }
  return { ...account, storageGeneration: account.storageGeneration + 1, storageKind: input.storageKind }
}

export type MigrationAction =
  | { action: 'start'; newVaultId: string }
  | { action: 'checkpoint'; checkpoint: JsonObject }
  | { action: 'counts'; counts: MigrationCounts }
  | { action: 'fence' }
  | { action: 'switch'; storageKind: StorageKind }
  | { action: 'rollback' }
  | { action: 'fail'; error: string }

/**
 * The migration state machine. Takes the current account and run (either may be
 * null for `start`) and returns the next ones, or throws. Both stores persist the
 * result inside the transaction that read the inputs.
 */
export function planMigration(
  uid: string,
  runId: string,
  account: AccountState | null,
  run: MigrationRun | null,
  step: MigrationAction,
): RollbackResult {
  assertUuid(runId, 'runId')
  if (step.action === 'start') {
    const acct = account ?? newAccount(uid)
    if (run) return { account: acct, run, reconcileRequired: false }
    if (acct.backend === 'vault' || acct.migrationState === 'fenced' || acct.migrationState === 'switched') {
      throw new MigrationStateError(acct.migrationState, 'start')
    }
    return {
      account: { ...acct, migrationState: 'copying', vaultId: acct.vaultId ?? step.newVaultId },
      run: { runId, state: 'copying', checkpoint: {}, sourceCounts: null, vaultCounts: null, error: null },
      reconcileRequired: false,
    }
  }
  if (!account || !run) throw new MigrationRunNotFoundError()
  const refuse = () => new MigrationStateError(run.state, step.action)
  const active = run.state === 'copying' || run.state === 'verifying'
  switch (step.action) {
    case 'checkpoint':
      if (!active && run.state !== 'fenced') throw refuse()
      if (!isPlainObject(step.checkpoint)) throw new CatalogValidationError('checkpoint must be an object')
      return { account, run: { ...run, checkpoint: step.checkpoint }, reconcileRequired: false }
    case 'counts': {
      if (!active && run.state !== 'fenced') throw refuse()
      if (!isPlainObject(step.counts?.source) || !isPlainObject(step.counts?.vault)) {
        throw new CatalogValidationError('counts need a source and a vault object')
      }
      const state: MigrationState = run.state === 'fenced' ? 'fenced' : 'verifying'
      return {
        account: { ...account, migrationState: state },
        run: { ...run, state, sourceCounts: step.counts.source, vaultCounts: step.counts.vault },
        reconcileRequired: false,
      }
    }
    case 'fence':
      if (run.state === 'fenced') return { account, run, reconcileRequired: false }
      if (!active) throw refuse()
      // Counts taken before the fence are dropped: the switch only trusts counts
      // recorded while writes were paused.
      return {
        account: { ...account, migrationState: 'fenced', writesPaused: true },
        run: { ...run, state: 'fenced', sourceCounts: null, vaultCounts: null },
        reconcileRequired: false,
      }
    case 'switch':
      if (run.state === 'switched') return { account, run, reconcileRequired: false }
      if (run.state !== 'fenced') throw refuse()
      if (step.storageKind !== 'argo_s3' && step.storageKind !== 'user_s3') {
        throw new CatalogValidationError('storageKind must be argo_s3 or user_s3')
      }
      if (!run.sourceCounts || !run.vaultCounts) throw new MigrationCountsError('missing')
      if (!sameJson(run.sourceCounts, run.vaultCounts)) throw new MigrationCountsError('mismatch')
      return {
        account: {
          ...account,
          backend: 'vault',
          migrationState: 'switched',
          storageGeneration: account.storageGeneration + 1,
          storageKind: step.storageKind,
          // Counts must have been rechecked after the fence. Never infer an
          // empty journal from missing counts, a missing account or a failed read.
          ...(step.storageKind === 'argo_s3' && account.storageGeneration === 0 &&
              !account.documentFormat && !account.fileMode && account.firstVaultWriteAtMs === null &&
              ['entry','conversation','message'].every(k => run.sourceCounts?.[k] === 0) &&
              Object.keys(run.sourceCounts).every(k =>
                ['entry','conversation','message','profile','preferences','state'].includes(k) ||
                run.sourceCounts?.[k] === 0)
            ? { documentFormat: 'argo-md/1' as const, minFormatVersion: 3 } : {}),
          writesPaused: false,
        },
        run: { ...run, state: 'switched' },
        reconcileRequired: false,
      }
    case 'rollback':
      if (run.state === 'rolled_back') return { account, run, reconcileRequired: false }
      if (!active && run.state !== 'fenced' && run.state !== 'switched') throw refuse()
      if (account.firstVaultWriteAtMs !== null) {
        // The vault already holds writes Firestore never saw. Stop writers and
        // leave the rest to a reconcile.
        return { account: { ...account, writesPaused: true }, run, reconcileRequired: true }
      }
      return {
        account: {
          ...account,
          backend: 'firestore',
          migrationState: 'rolled_back',
          ...(account.documentFormat ? {documentFormat: undefined, minFormatVersion: 1} : {}),
          writesPaused: false,
          // A client that already saw the switch must not keep committing.
          storageGeneration: account.storageGeneration + (run.state === 'switched' ? 1 : 0),
        },
        run: { ...run, state: 'rolled_back' },
        reconcileRequired: false,
      }
    case 'fail':
      if (!active) throw refuse()
      return {
        account: { ...account, migrationState: 'failed' },
        run: { ...run, state: 'failed', error: String(step.error).slice(0, 2000) },
        reconcileRequired: false,
      }
  }
}

// ---------------------------------------------------------------- SQL store

const ACCOUNT_COLUMNS = `(to_jsonb(journal_accounts)->>'markdown_generation')::integer AS markdown_generation,
  (to_jsonb(journal_accounts)->>'file_mode')::boolean AS file_mode, uid, backend, migration_state, storage_generation, storage_kind, vault_id,
  head_revision, head_manifest_sha256, writes_paused, min_format_version,
  (extract(epoch from first_vault_write_at) * 1000)::bigint AS first_vault_write_ms`

const ITEM_COLUMNS = `item_id, item_type, parent_id, entry_type, revision, deleted, segment_key, refs, flags,
  (extract(epoch from created_at) * 1000)::bigint AS created_ms,
  (extract(epoch from updated_at) * 1000)::bigint AS updated_ms`

const RUN_COLUMNS = 'run_id, state, checkpoint, source_counts, vault_counts, error'

const MS = "timestamptz 'epoch' + $N::bigint * interval '1 millisecond'"
const ms = (n: number) => MS.replace('$N', `$${n}`)

function toAccount(row: any): AccountState {
  return {
    ...(row.file_mode ? { fileMode: true } : {}),
    ...(row.markdown_generation != null ? { documentFormat: 'argo-md/1' as const } : {}),
    uid: row.uid,
    backend: row.backend,
    migrationState: row.migration_state,
    storageGeneration: Number(row.storage_generation),
    storageKind: row.storage_kind,
    vaultId: row.vault_id,
    headRevision: Number(row.head_revision),
    headManifestSha256: row.head_manifest_sha256,
    writesPaused: row.writes_paused,
    minFormatVersion: Number(row.min_format_version),
    firstVaultWriteAtMs: row.first_vault_write_ms === null ? null : Number(row.first_vault_write_ms),
  }
}

function toItem(row: any): CatalogItem {
  return {
    itemId: row.item_id,
    itemType: row.item_type,
    parentId: row.parent_id,
    entryType: row.entry_type,
    createdAtMs: Number(row.created_ms),
    updatedAtMs: Number(row.updated_ms),
    revision: Number(row.revision),
    deleted: row.deleted,
    segmentKey: row.segment_key,
    refs: row.refs,
    flags: row.flags,
  }
}

function toRun(row: any): MigrationRun {
  return {
    runId: row.run_id,
    state: row.state,
    checkpoint: row.checkpoint,
    sourceCounts: row.source_counts,
    vaultCounts: row.vault_counts,
    error: row.error,
  }
}

// Connection-level failures: Node socket errors, and the Postgres classes for
// connection exceptions (08), operator intervention (57) and resource limits (53).
function isConnectionError(err: any): boolean {
  const code = typeof err?.code === 'string' ? err.code : ''
  if (/^(ECONN|ENOTFOUND|ETIMEDOUT|EPIPE|EHOSTUNREACH|EAI_)/.test(code)) return true
  if (/^(08|57|53)/.test(code) && code.length === 5) return true
  return /timeout exceeded when trying to connect|Connection terminated/i.test(String(err?.message))
}

export class SqlCatalogStore implements CatalogStore {
  constructor(private readonly pool: Pool) {}

  /**
   * Runs `fn` in one transaction that first sets app.uid for row level security.
   * Every statement also filters on uid itself: the policy is the second check.
   */
  private async withUid<T>(uid: string, fn: (db: PoolClient) => Promise<T>): Promise<T> {
    assertUid(uid)
    let client: PoolClient
    try {
      client = await this.pool.connect()
    } catch (err) {
      throw new CatalogUnavailableError()
    }
    // A connection that drops mid-transaction emits 'error' on the client. Swallow
    // it here: the failing query below already rejects.
    const onError = () => undefined
    client.on('error', onError)
    let broken = false
    try {
      await client.query('BEGIN')
      await client.query("SELECT set_config('app.uid', $1, true)", [uid])
      const result = await fn(client)
      await client.query('COMMIT')
      return result
    } catch (err) {
      await client.query('ROLLBACK').catch(() => { broken = true })
      if (err instanceof CatalogError) throw err
      if (isConnectionError(err)) {
        broken = true
        throw new CatalogUnavailableError()
      }
      throw err
    } finally {
      client.removeListener('error', onError)
      client.release(broken)
    }
  }

  // The existing account deletion and row policies cover the enrollment check.
  async saveEnrollmentCheck(uid: string, envelope: unknown): Promise<void> {
    await this.withUid(uid, async db => {
      await db.query(
        `INSERT INTO journal_accounts (uid, enrollment_check) VALUES ($1, $2::jsonb)
         ON CONFLICT (uid) DO UPDATE SET enrollment_check = EXCLUDED.enrollment_check
         WHERE journal_accounts.backend = 'firestore' AND journal_accounts.migration_state = 'none'`,
        [uid, JSON.stringify(envelope)])
    })
  }

  async enrollmentCheck(uid: string): Promise<unknown> {
    return this.withUid(uid, async db => {
      const result = await db.query('SELECT enrollment_check FROM journal_accounts WHERE uid = $1', [uid])
      return result.rows[0]?.enrollment_check
    })
  }

  private async account(db: PoolClient, uid: string, lock: boolean): Promise<AccountState | null> {
    const { rows } = await db.query(
      `SELECT ${ACCOUNT_COLUMNS} FROM journal_accounts WHERE uid = $1${lock ? ' FOR UPDATE' : ''}`,
      [uid],
    )
    return rows[0] ? toAccount(rows[0]) : null
  }

  private async saveAccount(db: PoolClient, a: AccountState): Promise<AccountState> {
    const { rows } = await db.query(
      `UPDATE journal_accounts SET backend = $2, migration_state = $3, storage_generation = $4,
         storage_kind = $5, vault_id = $6, writes_paused = $7, updated_at = now(),
         markdown_generation = CASE WHEN $8::boolean THEN $4::integer ELSE NULL END,
         min_format_version = $9
       WHERE uid = $1 RETURNING ${ACCOUNT_COLUMNS}`,
      [a.uid, a.backend, a.migrationState, a.storageGeneration, a.storageKind, a.vaultId, a.writesPaused, !!a.documentFormat, a.minFormatVersion],
    )
    return toAccount(rows[0])
  }

  getAccount(uid: string): Promise<AccountState | null> {
    return this.withUid(uid, (db) => this.account(db, uid, false))
  }

  withMarkdown<T>(uid: string, vaultId: string, generation: number, writing: boolean,
    execute: (db: PoolClient) => Promise<T>): Promise<T> {
    return this.withUid(uid, async db => {
      const account = await this.account(db, uid, true)
      if (!account || account.documentFormat !== 'argo-md/1' || account.vaultId !== vaultId)
        throw new ClientUpdateRequiredError(account?.minFormatVersion ?? 3)
      if (account.storageGeneration !== generation) throw new StaleGenerationError(account.storageGeneration)
      if (writing && account.writesPaused) throw new WritesPausedError()
      return execute(db)
    })
  }

  assertWritable(uid: string, guard: WriteGuard): Promise<AccountState> {
    const runId = guardRunId(guard)
    return this.withUid(uid, async (db) => {
      const account = await this.account(db, uid, false)
      const run = account && runId ? await this.run(db, uid, runId, false) : null
      return checkWritable(account, guard, run)
    })
  }

  // Internal cutover only, after all devices have drained and upgraded.
  // Compare against the verified v1 head under the same lock as legacy commits.
  async enableItemFiles(uid: string, expected: Pick<AccountState,
    'vaultId' | 'storageGeneration' | 'headRevision' | 'headManifestSha256'>): Promise<void> {
    await this.withUid(uid, async db => {
      const account = checkWritable(await this.account(db, uid, true), {
        storageGeneration: expected.storageGeneration, formatVersion: 1,
      })
      if (account.backend !== 'vault' || account.storageKind !== 'argo_s3' ||
          !account.vaultId || account.vaultId !== expected.vaultId ||
          !['none', 'switched'].includes(account.migrationState) ||
          account.headRevision !== expected.headRevision ||
          account.headManifestSha256 !== expected.headManifestSha256 ||
          (account.headRevision > 0 && !account.headManifestSha256)) {
        throw new CatalogValidationError('Vault changed before file cutover')
      }
      await db.query(`UPDATE journal_accounts SET file_mode=true, min_format_version=2,
        updated_at=now() WHERE uid=$1`, [uid])
    })
  }

  // The cursor orders catalog notifications only. Clients compare each item's
  // own version, never the head of an unrelated conversation or journal.
  async saveFiles(uid: string, body: unknown, put: FileWriter) {
    const parsed = fileRequest.safeParse(body)
    if (!parsed.success) throw new CatalogValidationError('Invalid sealed files')
    const { files, objects, operationId, storageGeneration, vaultId } = parsed.data
    const ids = files.map(f => f.row.itemId)
    if (new Set(ids).size !== ids.length) throw new CatalogValidationError('Repeated item ID')
    for (const object of objects) {
      const data = Buffer.from(object.data, 'base64')
      if (data.subarray(0,4).toString() !== 'LLM1' || !files.some(f => f.row.itemType === 'conversation' &&
          !f.row.deleted && f.row.refs.includes(object.key))) throw new CatalogValidationError('Unbound recording')
    }
    const result = await this.withUid(uid, async db => {
      const account = checkWritable(await this.account(db, uid, true), { storageGeneration, formatVersion: 2 })
      if (!account.fileMode || account.vaultId !== vaultId) throw new CatalogValidationError('Wrong vault format')
      const receipt = (await db.query('SELECT * FROM vault_file_receipts WHERE uid=$1 AND operation_id=$2', [uid, operationId])).rows[0]
      if (receipt) {
        if (receipt.generation !== storageGeneration || JSON.stringify(receipt.item_ids) !== JSON.stringify(ids))
          throw new CatalogValidationError('Operation ID reused')
        return { cursor: Number(receipt.cursor), replayed: true }
      }
      const cursor = account.headRevision + 1
      const prior = await db.query('SELECT item_id,item_type,revision,deleted,segment_key,flags FROM vault_items WHERE uid=$1 AND item_id=ANY($2::text[])', [uid, ids])
      const rows = files.map(({base,row,envelope}) => {
        const old = prior.rows.find(r => r.item_id === row.itemId)
        if ((old ? fileVersion(old.segment_key, Number(old.revision)) : 0) !== base ||
            old?.deleted || (old && old.item_type !== row.itemType) ||
            (old?.flags.localModel && !row.flags.localModel && !row.deleted))
          throw new CatalogError('item_conflict', 'Item has changed')
        const data = Buffer.from(JSON.stringify(envelope))
        return { ...row, data: data.toString('base64'),
          key: 'vault/items/' + hash(row.itemId) + '/' + (base + 1) + '/' + hash(data) }
      })
      // A call references an immutable recording. Store it before referencing it.
      for (const object of objects) await put(object.key, Buffer.from(object.data, 'base64'))
      await db.query(`INSERT INTO vault_items(uid,item_id,item_type,parent_id,entry_type,created_at,updated_at,
          revision,deleted,segment_key,refs,flags,pending_file)
        SELECT $1,d."itemId",d."itemType",d."parentId",d."entryType",
          timestamptz 'epoch' + d."createdAtMs" * interval '1 millisecond',
          timestamptz 'epoch' + d."updatedAtMs" * interval '1 millisecond',
          $2,d.deleted,d.key,d.refs,d.flags,decode(d.data,'base64')
        FROM jsonb_to_recordset($3::jsonb) AS d("itemId" text,"itemType" text,"parentId" text,"entryType" text,
          "createdAtMs" bigint,"updatedAtMs" bigint,deleted boolean,key text,refs jsonb,flags jsonb,data text)
        ON CONFLICT(uid,item_id) DO UPDATE SET updated_at=EXCLUDED.updated_at,revision=EXCLUDED.revision,
          deleted=EXCLUDED.deleted,segment_key=EXCLUDED.segment_key,refs=EXCLUDED.refs,flags=EXCLUDED.flags,
          pending_file=EXCLUDED.pending_file`, [uid,cursor,JSON.stringify(rows)])
      await db.query('INSERT INTO vault_file_receipts(uid,operation_id,generation,item_ids,cursor) VALUES($1,$2,$3,$4,$5)',
        [uid,operationId,storageGeneration,ids,cursor])
      await db.query('UPDATE journal_accounts SET head_revision=$2,updated_at=now(),first_vault_write_at=COALESCE(first_vault_write_at,now()) WHERE uid=$1',[uid,cursor])
      return { cursor, replayed: false }
    })
    await this.flushFiles(uid, ids, put)
    return { committed: true, ...result }
  }

  async flushFiles(uid: string, ids: string[], put: FileWriter, byKey = false) {
    const pending = await this.withUid(uid, async db => (await db.query(
      `SELECT item_id FROM vault_items WHERE uid=$1 AND ${byKey ? 'segment_key' : 'item_id'}=ANY($2::text[])
       AND pending_file IS NOT NULL`, [uid,ids])).rows)
    for (let n = 0; n < pending.length; n += 6) {
      await Promise.all(pending.slice(n,n+6).map(({item_id}) => this.withUid(uid, async db => {
        const account = await db.query(`SELECT (to_jsonb(journal_accounts)->>'markdown_generation') AS generation
          FROM journal_accounts WHERE uid=$1 FOR SHARE`, [uid])
        if (account.rows[0]?.generation != null) throw new ClientUpdateRequiredError(3)
        const row = (await db.query('SELECT segment_key,pending_file FROM vault_items WHERE uid=$1 AND item_id=$2 FOR UPDATE',[uid,item_id])).rows[0]
        if (!row?.pending_file) return
        await put(row.segment_key, row.pending_file)
        await db.query('UPDATE vault_items SET pending_file=NULL WHERE uid=$1 AND item_id=$2',[uid,item_id])
      })))
    }
  }

  async commitRevision(uid: string, input: CommitInput, publish?: (account: AccountState) => Promise<string>): Promise<CommitResult> {
    const delta = normalizeCommit(input)
    return this.withUid(uid, async (db) => {
      // The row lock serialises every commit of one account.
      const account = await this.account(db, uid, true)
      if (!account) throw new AccountNotFoundError()
      if (account.documentFormat && input.formatVersion !== 3) throw new ClientUpdateRequiredError(account.minFormatVersion)

      // Replay before any other check: an operation that already committed keeps
      // returning its original answer, even if the head has moved on or writes
      // have since been paused.
      const prior = await db.query(
        'SELECT response FROM vault_revisions WHERE uid = $1 AND operation_id = $2',
        [uid, input.operationId],
      )
      if (prior.rows[0]) return { ...(prior.rows[0].response as CommitResult), replayed: true }

      const runId = guardRunId(input)
      const run = runId ? await this.run(db, uid, runId) : null
      if (account.fileMode) throw new ClientUpdateRequiredError(2)
      checkCommit(account, input, run)
      if (runId && writesThroughFence(account, run)) {
        // Counts recorded before this commit no longer describe the vault.
        await db.query(
          `UPDATE vault_migration_runs SET source_counts = NULL, vault_counts = NULL, updated_at = now()
           WHERE uid = $1 AND run_id = $2`,
          [uid, runId],
        )
      }
      // Publish only after replay, generation, fence and predecessor checks
      // under the account lock. A failed publish rolls the transaction back.
      const result: CommitResult = {
        ...(publish ? { pointerEtag: await publish(account) } : {}),
        committed: true, revision: input.revision, cursor: input.revision, replayed: false,
      }
      await db.query(
        `INSERT INTO vault_revisions (uid, storage_generation, revision, predecessor, operation_id,
           manifest_key, manifest_sha256, device_id, item_count, response)
         VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10::jsonb)`,
        [uid, input.storageGeneration, input.revision, input.expectedPredecessor, input.operationId,
          input.manifestKey, input.manifestSha256, input.deviceId, delta.length, JSON.stringify(result)],
      )
      if (delta.length > 0) {
        // The WHERE on the conflict branch is the last line of defence: a row is
        // only ever replaced by a newer revision.
        await db.query(
          `INSERT INTO vault_items (uid, item_id, item_type, parent_id, entry_type, created_at,
             updated_at, revision, deleted, segment_key, refs, flags)
           SELECT $1, d."itemId", d."itemType", d."parentId", d."entryType",
             timestamptz 'epoch' + d."createdAtMs" * interval '1 millisecond',
             timestamptz 'epoch' + d."updatedAtMs" * interval '1 millisecond',
             $2::bigint, d.deleted, d."segmentKey", d.refs, d.flags
           FROM jsonb_to_recordset($3::jsonb) AS d("itemId" text, "itemType" text, "parentId" text,
             "entryType" text, "createdAtMs" bigint, "updatedAtMs" bigint, deleted boolean,
             "segmentKey" text, refs jsonb, flags jsonb)
           ON CONFLICT (uid, item_id) DO UPDATE SET
             item_type = EXCLUDED.item_type, parent_id = EXCLUDED.parent_id,
             entry_type = EXCLUDED.entry_type, created_at = EXCLUDED.created_at,
             updated_at = EXCLUDED.updated_at, revision = EXCLUDED.revision,
             deleted = EXCLUDED.deleted, segment_key = EXCLUDED.segment_key,
             refs = EXCLUDED.refs, flags = EXCLUDED.flags
           WHERE vault_items.revision < EXCLUDED.revision`,
          [uid, input.revision, JSON.stringify(delta)],
        )
      }
      const moved = await db.query(
        `UPDATE journal_accounts SET head_revision = $2, head_manifest_sha256 = $3, updated_at = now(),
           first_vault_write_at = COALESCE(first_vault_write_at, CASE WHEN backend = 'vault' THEN now() END)
         WHERE uid = $1 AND head_revision = $4`,
        [uid, input.revision, input.manifestSha256, input.expectedPredecessor],
      )
      if (moved.rowCount !== 1) throw new PredecessorMismatchError(account.headRevision)
      return result
    })
  }

  async listChanges(uid: string, query: ChangesQuery): Promise<ChangesPage> {
    const limit = clampChangesLimit(query)
    return this.withUid(uid, async (db) => {
      const head = (await this.account(db, uid, false))?.headRevision ?? 0
      const { rows } = await db.query(
        `SELECT ${ITEM_COLUMNS} FROM vault_items WHERE uid = $1 AND revision > $2
         ORDER BY revision, item_id LIMIT $3`,
        [uid, query.after, limit + 1],
      )
      return buildChangesPage(rows.map(toItem), limit, query.after, head, async (revision) => {
        const whole = await db.query(
          `SELECT ${ITEM_COLUMNS} FROM vault_items WHERE uid = $1 AND revision = $2 ORDER BY item_id`,
          [uid, revision],
        )
        return whole.rows.map(toItem)
      })
    })
  }

  async listTimeline(uid: string, query: TimelineQuery): Promise<TimelinePage> {
    const limit = clampTimelineLimit(query)
    return this.withUid(uid, async (db) => {
      const head = (await this.account(db, uid, false))?.headRevision ?? 0
      const activity = query.type === 'conversation' && query.activity
      const column = activity ? 'updated_at' : 'created_at'
      // The cursor carries the selected sort time. The row comparison keeps the
      // order total when many items share one timestamp.
      const params: unknown[] = [uid, query.type, limit + 1]
      let keyset = ''
      if (query.before) {
        params.push(query.before.createdAtMs, query.before.itemId)
        keyset = `AND (${column}, item_id) < (${ms(4)}, $5::text)`
      }
      const { rows } = await db.query(
        `SELECT ${ITEM_COLUMNS} FROM vault_items
         WHERE uid = $1 AND item_type = $2 AND NOT deleted ${keyset}
         ORDER BY ${column} DESC, item_id DESC LIMIT $3`,
        params,
      )
      const refs = rows.slice(0, limit).map(toItem)
      const last = refs[refs.length - 1]
      const next = rows.length > limit ? { createdAtMs: activity ? last.updatedAtMs : last.createdAtMs, itemId: last.itemId } : null
      return { refs, next, headRevision: head }
    })
  }

  // Keep account and live-file constraints inside SQL, including the other
  // end of every link. The same selection feeds browsing and semantic search.
  async findFiles(uid: string, filter: FileFilter, limit = 101) {
    return this.withUid(uid, async db => {
      const { rows } = await db.query(`
        SELECT i.item_id, i.item_type, i.entry_type, i.segment_key, i.revision,
          (extract(epoch FROM i.updated_at) * 1000)::bigint AS updated_ms,
          i.flags -> 'links' AS links, (i.flags ? 'localModel' AND i.flags -> 'localModel' <> 'false'::jsonb) AS local_model
        FROM vault_items i
        JOIN journal_accounts a ON a.uid=i.uid AND a.backend='vault'
        WHERE i.uid=$1 AND NOT i.deleted
          AND ($2::text IS NULL OR i.item_id=$2)
          AND ($3::text IS NULL OR i.item_type=$3)
          AND ($4::text IS NULL OR i.entry_type=$4)
          AND ($5::bigint IS NULL OR i.updated_at >= to_timestamp($5::double precision / 1000))
          AND ($6::text IS NULL OR (
            i.flags ? 'links' AND (i.flags -> 'links') ? $6
            AND EXISTS (SELECT 1 FROM vault_items t WHERE t.uid=i.uid AND t.item_id=$6 AND NOT t.deleted)))
          AND ($7::text IS NULL OR EXISTS (
            SELECT 1 FROM vault_items s WHERE s.uid=i.uid AND s.item_id=$7
              AND NOT s.deleted AND (s.flags -> 'links') ? i.item_id))
          AND ($8::text IS NULL OR i.item_id > $8)
        ORDER BY i.item_id LIMIT $9`, [uid, filter.itemId, filter.itemType, filter.entryType,
        filter.updatedSinceMs, filter.linksTo, filter.linkedFrom, filter.after, limit])
      return rows.map(r => ({
        itemId: String(r.item_id), itemType: String(r.item_type), entryType: r.entry_type as string | null,
        updatedAtMs: Number(r.updated_ms), revision: fileVersion(r.segment_key, Number(r.revision)),
        links: fileLinks.safeParse(r.links).data ?? [], localModel: Boolean(r.local_model),
      }))
    })
  }

  async getItems(uid: string, itemIds: string[]): Promise<CatalogItem[]> {
    assertItemIds(itemIds)
    if (itemIds.length === 0) return []
    return this.withUid(uid, async (db) => {
      const { rows } = await db.query(
        `SELECT ${ITEM_COLUMNS} FROM vault_items
         WHERE uid = $1 AND item_id = ANY($2::text[]) AND NOT deleted`,
        [uid, itemIds],
      )
      return rows.map(toItem)
    })
  }

  async getMigrationRun(uid: string, runId: string): Promise<MigrationRun | null> {
    assertUuid(runId, 'runId')
    return this.withUid(uid, (db) => this.run(db, uid, runId))
  }

  private async run(db: PoolClient, uid: string, runId: string, lock = true): Promise<MigrationRun | null> {
    const { rows } = await db.query(
      `SELECT ${RUN_COLUMNS} FROM vault_migration_runs WHERE uid = $1 AND run_id = $2${lock ? ' FOR UPDATE' : ''}`,
      [uid, runId],
    )
    return rows[0] ? toRun(rows[0]) : null
  }

  private async migrate(uid: string, rawRunId: string, step: MigrationAction): Promise<RollbackResult> {
    assertUuid(rawRunId, 'runId')
    const runId = rawRunId.toLowerCase()
    return this.withUid(uid, async (db) => {
      if (step.action === 'start') {
        await db.query('INSERT INTO journal_accounts (uid) VALUES ($1) ON CONFLICT (uid) DO NOTHING', [uid])
      }
      const account = await this.account(db, uid, true)
      const run = account ? await this.run(db, uid, runId) : null
      const next = planMigration(uid, runId, account, run, step)
      if (next.account.documentFormat && !account?.documentFormat) {
        const occupied = await db.query(
          `SELECT 1 FROM vault_items WHERE uid=$1 AND item_type IN ('entry','conversation','messages')
           UNION ALL SELECT 1 FROM vault_markdown_heads WHERE uid=$1 LIMIT 1`, [uid])
        if (occupied.rows.length) throw new MigrationCountsError('mismatch')
      }
      const saved = await this.saveAccount(db, next.account)
      const r = next.run
      await db.query(
        `INSERT INTO vault_migration_runs (uid, run_id, state, checkpoint, source_counts, vault_counts, error)
         VALUES ($1, $2, $3, $4::jsonb, $5::jsonb, $6::jsonb, $7)
         ON CONFLICT (uid, run_id) DO UPDATE SET state = EXCLUDED.state, checkpoint = EXCLUDED.checkpoint,
           source_counts = EXCLUDED.source_counts, vault_counts = EXCLUDED.vault_counts,
           error = EXCLUDED.error, updated_at = now()`,
        [uid, runId, r.state, JSON.stringify(r.checkpoint),
          r.sourceCounts && JSON.stringify(r.sourceCounts), r.vaultCounts && JSON.stringify(r.vaultCounts),
          r.error],
      )
      return { account: saved, run: r, reconcileRequired: next.reconcileRequired }
    })
  }

  private async migrateResult(uid: string, runId: string, step: MigrationAction): Promise<MigrationResult> {
    const { account, run } = await this.migrate(uid, runId, step)
    return { account, run }
  }

  startMigration(uid: string, runId: string): Promise<MigrationResult> {
    return this.migrateResult(uid, runId, { action: 'start', newVaultId: randomUUID() })
  }

  checkpointMigration(uid: string, runId: string, checkpoint: JsonObject): Promise<MigrationResult> {
    return this.migrateResult(uid, runId, { action: 'checkpoint', checkpoint })
  }

  recordMigrationCounts(uid: string, runId: string, counts: MigrationCounts): Promise<MigrationResult> {
    return this.migrateResult(uid, runId, { action: 'counts', counts })
  }

  fenceMigration(uid: string, runId: string): Promise<MigrationResult> {
    return this.migrateResult(uid, runId, { action: 'fence' })
  }

  switchMigration(uid: string, runId: string, options: { storageKind: StorageKind }): Promise<MigrationResult> {
    return this.migrateResult(uid, runId, { action: 'switch', storageKind: options.storageKind })
  }

  rollbackMigration(uid: string, runId: string): Promise<RollbackResult> {
    return this.migrate(uid, runId, { action: 'rollback' })
  }

  failMigration(uid: string, runId: string, error: string): Promise<MigrationResult> {
    return this.migrateResult(uid, runId, { action: 'fail', error })
  }

  setWritesPaused(uid: string, paused: boolean): Promise<AccountState> {
    return this.withUid(uid, async (db) => {
      const account = await this.account(db, uid, true)
      if (!account) throw new AccountNotFoundError()
      return this.saveAccount(db, { ...account, writesPaused: paused })
    })
  }

  advanceStorageGeneration(
    uid: string,
    input: { expectedGeneration: number; storageKind: StorageKind },
  ): Promise<AccountState> {
    return this.withUid(uid, async (db) => {
      return this.saveAccount(db, planGeneration(await this.account(db, uid, true), input))
    })
  }
}
