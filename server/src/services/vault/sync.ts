import { fileVersion } from './itemFiles'
import {
  CatalogError,
  CatalogValidationError,
  ClientUpdateRequiredError,
  MigrationCountsError,
  MigrationStateError,
  PredecessorMismatchError,
  StaleGenerationError,
  type AccountState,
  type CatalogItem,
  type CatalogStore,
  type ChangesPage,
  type ChangesQuery,
  type CommitInput,
  type TimelineCursor,
  type TimelinePage,
  type TimelineQuery,
} from './catalogStore'

// Wire format of the vault sync routes: request parsing, response shaping and the
// one mapping from catalog errors to HTTP. The routes in routes/vault.ts stay thin
// and every rule about ordering or ownership stays in the catalog store.
//
// Nothing here reads or logs entry content. The catalog holds types, dates and
// object keys only.

export const FORMAT_HEADER = 'x-argo-vault-format'
export const DEVICE_HEADER = 'x-argo-device-id'
const MAX_DEVICE_ID_LENGTH = 128

type Headers = Record<string, string | string[] | undefined>
type Query = Record<string, unknown>

// ---------------------------------------------------------------- errors

export interface HttpError {
  status: number
  body: Record<string, unknown>
}

const STATUS_BY_CODE: Record<CatalogError['code'], number> = {
  invalid_request: 400,
  account_not_found: 404,
  migration_run_not_found: 404,
  predecessor_mismatch: 409,
  item_conflict: 409,
  stale_generation: 409,
  migration_state: 409,
  migration_counts: 409,
  writes_paused: 423,
  client_update_required: 426,
  vault_unavailable: 503,
}

/** Thrown by route code for refusals that are not catalog errors. */
export class VaultHttpError extends Error {
  constructor(
    readonly status: number,
    readonly code: string,
    readonly extra: Record<string, unknown> = {},
  ) {
    super(code)
    this.name = 'VaultHttpError'
  }
}

export const VAULT_UNAVAILABLE: HttpError = { status: 503, body: { error: 'vault_unavailable' } }

/**
 * Maps any thrown value to a status and a JSON body with a stable `error` code.
 * Returns null for an error this layer does not know, so the caller can log it
 * and answer 500.
 */
export function toHttpError(err: unknown): HttpError | null {
  if (err instanceof VaultHttpError) {
    return { status: err.status, body: { error: err.code, ...err.extra } }
  }
  if (!(err instanceof CatalogError)) return null
  const body: Record<string, unknown> = { error: err.code }
  if (err instanceof PredecessorMismatchError) body.headRevision = err.headRevision
  else if (err instanceof StaleGenerationError) body.storageGeneration = err.storageGeneration
  else if (err instanceof ClientUpdateRequiredError) body.minFormatVersion = err.minFormatVersion
  else if (err instanceof MigrationStateError) body.state = err.state
  else if (err instanceof MigrationCountsError) body.reason = err.reason
  else if (err instanceof CatalogValidationError) body.message = err.message
  return { status: STATUS_BY_CODE[err.code] ?? 500, body }
}

// ---------------------------------------------------------------- parsing

function header(headers: Headers, name: string): string | undefined {
  const value = headers[name]
  return Array.isArray(value) ? value[0] : value
}

function parseCount(raw: unknown, field: string): number {
  if (typeof raw !== 'string' || !/^\d{1,16}$/.test(raw)) {
    throw new CatalogValidationError(`${field} must be a non-negative integer`)
  }
  return Number(raw)
}

/**
 * The client's vault format from X-Argo-Vault-Format. A missing header counts as
 * format 0, which every account refuses with client_update_required.
 */
export function readFormatVersion(headers: Headers): number {
  const raw = header(headers, FORMAT_HEADER)
  if (raw === undefined || raw === '') return 0
  return parseCount(raw.trim(), 'X-Argo-Vault-Format')
}

export function readDeviceId(headers: Headers): string {
  const raw = (header(headers, DEVICE_HEADER) ?? '').trim()
  if (raw.length === 0) throw new CatalogValidationError('X-Argo-Device-Id is required')
  if (raw.length > MAX_DEVICE_ID_LENGTH) throw new CatalogValidationError('X-Argo-Device-Id is too long')
  return raw
}

/**
 * Builds the commit input from the request. The owner is not part of it: the
 * route passes the authenticated uid to the store separately, so a `uid` in the
 * body is never read. The store validates every field.
 */
export function parseCommit(body: unknown, headers: Headers): CommitInput {
  if (typeof body !== 'object' || body === null || Array.isArray(body)) {
    throw new CatalogValidationError('body must be a JSON object')
  }
  const b = body as Record<string, any>
  return {
    operationId: b.operationId,
    storageGeneration: b.storageGeneration,
    expectedPredecessor: b.expectedPredecessor,
    revision: b.revision,
    manifestKey: b.manifestKey,
    manifestSha256: b.manifestSha256,
    deviceId: readDeviceId(headers),
    formatVersion: readFormatVersion(headers),
    migrationRunId: b.migrationRunId ?? undefined,
    delta: b.delta,
  }
}

export function parseChangesQuery(query: Query): ChangesQuery {
  return {
    after: query.after === undefined ? 0 : parseCount(query.after, 'after'),
    limit: query.limit === undefined ? undefined : parseCount(query.limit, 'limit'),
  }
}

/** `<createdAtMs>.<itemId>`: the digits before the first dot, then the ID as is. */
export function parseTimelineCursor(raw: unknown): TimelineCursor {
  const text = typeof raw === 'string' ? raw : ''
  const dot = text.indexOf('.')
  if (dot < 1 || dot === text.length - 1) {
    throw new CatalogValidationError('before must be <createdAtMs>.<itemId>')
  }
  return { createdAtMs: parseCount(text.slice(0, dot), 'before'), itemId: text.slice(dot + 1) }
}

export function formatTimelineCursor(cursor: TimelineCursor): string {
  return `${cursor.createdAtMs}.${cursor.itemId}`
}

export function parseTimelineQuery(query: Query): TimelineQuery {
  return {
    ...(query.type === 'conversation' && query.order === 'activity' ? { activity: true } : {}),
    type: (query.type === undefined ? 'entry' : query.type) as TimelineQuery['type'],
    limit: query.limit === undefined ? undefined : parseCount(query.limit, 'limit'),
    before: query.before === undefined ? undefined : parseTimelineCursor(query.before),
  }
}

export function parseItemIds(query: Query): string[] {
  if (typeof query.ids !== 'string' || query.ids.length === 0) {
    throw new CatalogValidationError('ids is required')
  }
  return query.ids.split(',').filter((id) => id.length > 0)
}

// ---------------------------------------------------------------- responses

export const FIRESTORE_ACCOUNT = { backend: 'firestore', migrationState: 'none' } as const

export function accountResponse(uid: string, account: AccountState | null): Record<string, unknown> {
  if (!account) return { ...FIRESTORE_ACCOUNT }
  return {
    ...(account.fileMode ? { fileMode: true } : {}),
    ...(account.documentFormat ? { documentFormat: account.documentFormat } : {}),
    backend: account.backend,
    migrationState: account.migrationState,
    storageGeneration: account.storageGeneration,
    storageKind: account.storageKind,
    vaultId: account.vaultId,
    headRevision: account.headRevision,
    headManifestSha256: account.headManifestSha256,
    writesPaused: account.writesPaused,
    minFormatVersion: account.minFormatVersion,
    root: `users/${uid}/`,
  }
}

export function changeResponse(item: CatalogItem): Record<string, unknown> {
  return {
    itemId: item.itemId,
    itemType: item.itemType,
    parentId: item.parentId,
    entryType: item.entryType,
    revision: fileVersion(item.segmentKey, item.revision),
    deleted: item.deleted,
    createdAtMs: item.createdAtMs,
    updatedAtMs: item.updatedAtMs,
    segmentKey: item.segmentKey,
    refs: item.refs,
    flags: item.flags,
  }
}

export function changesResponse(page: ChangesPage): Record<string, unknown> {
  return {
    items: page.items.map(changeResponse),
    cursor: page.cursor,
    headRevision: page.headRevision,
    hasMore: page.hasMore,
  }
}

/**
 * One timeline or search-hit ref. `thumbnailRef` is the object key the writer
 * named in `flags.thumbnailRef`, or null: the server does not guess which of
 * `refs` is a thumbnail.
 */
export function refResponse(item: CatalogItem): Record<string, unknown> {
  const thumbnail = item.flags.thumbnailRef
  return {
    itemId: item.itemId,
    itemType: item.itemType,
    parentId: item.parentId,
    entryType: item.entryType,
    createdAtMs: item.createdAtMs,
    updatedAtMs: item.updatedAtMs,
    revision: fileVersion(item.segmentKey, item.revision),
    segmentKey: item.segmentKey,
    refs: item.refs,
    thumbnailRef: typeof thumbnail === 'string' && thumbnail.length > 0 ? thumbnail : null,
  }
}

export function timelineResponse(page: TimelinePage): Record<string, unknown> {
  return {
    refs: page.refs.map(refResponse),
    next: page.next ? formatTimelineCursor(page.next) : null,
    headRevision: page.headRevision,
  }
}

// ---------------------------------------------------------------- object URL gate

/** Migration states in which a Firestore account has a run that may write vault objects. */
const COPYING_STATES: ReadonlySet<string> = new Set(['copying', 'verifying', 'fenced'])

/**
 * Gate for POST /object-urls, run by the object URL handler before anything is
 * signed. Reads (get, head) always pass, so a paused or fenced account can still
 * be read and exported. A request holding a put or a delete is a write:
 *
 * - it must name the account's current storage generation, the account must be
 *   writable and the client format current (the catalog's write check);
 * - while the account is fenced it must name the fenced run in `migrationRunId`;
 * - an account still on Firestore may write only while it has an active
 *   migration run and its uid is on the migration allow list. A user with no
 *   account row, or whose run failed or rolled back, gets no write URL.
 *
 * An account that has not switched yet is on generation 0 (the migrator copying).
 * The object URL handler only accepts a positive storageGeneration, so a missing
 * one counts as 0.
 *
 * Refusals are thrown as `{ httpStatus, body }`, the hook's contract, with the
 * same codes and extra fields as every other vault route.
 */
export async function authorizeObjectUrls(
  store: CatalogStore,
  allowList: ReadonlySet<string>,
  uid: string,
  storageGeneration: number | undefined,
  req: { body?: unknown; headers: Headers },
): Promise<void> {
  const body = (req.body ?? {}) as { objects?: unknown; migrationRunId?: unknown }
  const mutates = Array.isArray(body.objects)
    && body.objects.some((o) => o?.op === 'put' || o?.op === 'delete')
  if (!mutates) return
  try {
    const account = await store.assertWritable(uid, {
      storageGeneration: storageGeneration ?? 0,
      formatVersion: readFormatVersion(req.headers),
      migrationRunId: (body.migrationRunId ?? undefined) as string | undefined,
    })
    if (account.fileMode && Array.isArray(body.objects) && body.objects.some(o =>
      (o?.op === 'put' || o?.op === 'delete') && !/^vault\/objects\//.test(o.key))) {
      throw new VaultHttpError(403, 'catalog_write_required')
    }
    if (account.backend === 'firestore') {
      if (!allowList.has(uid)) throw new VaultHttpError(403, 'migration_not_allowed')
      if (!COPYING_STATES.has(account.migrationState)) {
        throw new MigrationStateError(account.migrationState, 'an object write')
      }
    }
  } catch (err) {
    const mapped = toHttpError(err)
    if (!mapped) throw err
    throw { httpStatus: mapped.status, body: mapped.body }
  }
}
