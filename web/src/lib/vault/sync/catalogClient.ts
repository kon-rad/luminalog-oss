// Client for the vault sync routes of the API (`/v1/vault/*`), reached through
// the same-origin proxies under `/api/vault/*`.
//
//   GET  /account    which backend the account is on, and the vault head
//   POST /revisions  commit one revision and its catalog delta
//   GET  /changes    catalog rows changed after a cursor
//   GET  /timeline   newest-first refs of entries or conversations, 20 a page
//   GET  /items      refs by ID
//
// Every refusal the routes document is a typed error. Callers branch on the
// class, never on message text. The client belongs to one account: a request
// is refused before it is sent, and its answer discarded, once another account
// is signed in.

import { AccountChangedError } from '../storage/objectUrls'

/** The vault format version this client writes. Sent as `X-Argo-Vault-Format`. */
export const CLIENT_FORMAT_VERSION = 1
export const FORMAT_HEADER = 'x-argo-vault-format'
export const DEVICE_HEADER = 'x-argo-device-id'
export const CATALOG_BASE_PATH = '/api/vault'
export const TIMELINE_PAGE_SIZE = 20
export const MAX_ITEM_IDS = 100
export const MAX_DELTA_ROWS = 500
export const DEFAULT_CHANGES_LIMIT = 200

export type VaultItemType = 'entry' | 'conversation' | 'messages' | 'chunkmap' | string

export interface FirestoreAccount {
  backend: 'firestore'
  migrationState: string
}

export interface VaultAccount {
  documentFormat?: 'argo-md/1'
  fileMode?: boolean
  backend: 'vault'
  migrationState: string
  storageGeneration: number
  storageKind: string | null
  vaultId: string
  headRevision: number
  headManifestSha256: string | null
  writesPaused: boolean
  minFormatVersion: number
  root: string
}

export type AccountResponse = FirestoreAccount | VaultAccount

export interface DeltaRow {
  itemId: string
  itemType: VaultItemType
  parentId?: string | null
  entryType?: string | null
  createdAtMs: number
  updatedAtMs: number
  deleted: boolean
  segmentKey: string
  refs?: string[]
  flags?: Record<string, unknown>
}

export interface CommitRequest {
  operationId: string
  storageGeneration: number
  expectedPredecessor: number
  revision: number
  manifestKey: string
  manifestSha256: string
  delta: DeltaRow[]
}

export interface CommitResponse {
  committed: boolean
  revision: number
  cursor: number
  replayed: boolean
}

export interface ChangeItem {
  itemId: string
  itemType: VaultItemType
  parentId: string | null
  entryType: string | null
  revision: number
  deleted: boolean
  createdAtMs: number
  updatedAtMs: number
  segmentKey: string
  refs: string[]
  flags: Record<string, unknown>
}

export interface ChangesResponse {
  items: ChangeItem[]
  cursor: number
  headRevision: number
  hasMore: boolean
}

export interface ItemRef {
  itemId: string
  itemType: VaultItemType
  parentId: string | null
  entryType: string | null
  createdAtMs: number
  updatedAtMs: number
  revision: number
  segmentKey: string
  refs: string[]
  thumbnailRef: string | null
}

export interface TimelineResponse {
  refs: ItemRef[]
  /** `<createdAtMs>.<itemId>` of the last ref when another page exists, else null. */
  next: string | null
  headRevision: number
}

export type TimelineType = 'entry' | 'conversation'

/** The five operations the sync engine and the repositories need. Tests implement it in memory. */
export interface CatalogApi {
  saveFiles?(body: unknown): Promise<void>
  getAccount(): Promise<AccountResponse>
  commitRevision(request: CommitRequest): Promise<CommitResponse>
  changes(after: number, limit?: number): Promise<ChangesResponse>
  timeline(type: TimelineType, before?: string | null, limit?: number): Promise<TimelineResponse>
  items(ids: string[]): Promise<ItemRef[]>
}

// ---------------------------------------------------------------- errors

/** Any refusal or failure of a vault sync route. `status` is 0 when no response arrived. */
export class CatalogError extends Error {
  readonly status: number
  readonly code: string
  constructor(status: number, code: string, message?: string) {
    super(message ?? `Vault route failed: ${code} (${status})`)
    this.name = new.target.name
    this.status = status
    this.code = code
  }
}

/** 409: the catalog head is not the predecessor this commit named. */
export class PredecessorMismatchError extends CatalogError {
  readonly headRevision: number
  constructor(headRevision: number) {
    super(409, 'predecessor_mismatch')
    this.headRevision = headRevision
  }
}

/** 409: the account moved to another storage generation. Stop writing to this vault. */
export class StaleGenerationError extends CatalogError {
  readonly storageGeneration: number | null
  constructor(storageGeneration: number | null) {
    super(409, 'stale_generation')
    this.storageGeneration = storageGeneration
  }
}

/** 423: a migration, provider switch or rollback holds writes. Keep the operation and retry later. */
export class WritesPausedError extends CatalogError {
  constructor() {
    super(423, 'writes_paused')
  }
}

/** 426: this client's vault format is older than the account accepts for writes. */
export class ClientUpdateRequiredError extends CatalogError {
  readonly minFormatVersion: number | null
  constructor(minFormatVersion: number | null) {
    super(426, 'client_update_required')
    this.minFormatVersion = minFormatVersion
  }
}

/** 503: the API has no catalog configured or cannot reach it. */
export class VaultUnavailableError extends CatalogError {
  constructor(status = 503, code = 'vault_unavailable') {
    super(status, code)
  }
}

/** No response: offline, timed out, or the proxy could not reach the API. */
export class CatalogNetworkError extends CatalogError {
  constructor(message = 'The vault API could not be reached') {
    super(0, 'network', message)
  }
}

/** The typed error for one refusal body. Exported so the object URL path can map the same codes. */
export function catalogErrorFor(status: number, body: Record<string, unknown>): CatalogError {
  const code = typeof body.error === 'string' ? body.error : `http_${status}`
  const count = (value: unknown): number | null =>
    typeof value === 'number' && Number.isSafeInteger(value) && value >= 0 ? value : null
  if (code === 'predecessor_mismatch') return new PredecessorMismatchError(count(body.headRevision) ?? 0)
  if (code === 'stale_generation') return new StaleGenerationError(count(body.storageGeneration))
  if (code === 'writes_paused' || status === 423) return new WritesPausedError()
  if (code === 'client_update_required' || status === 426) {
    return new ClientUpdateRequiredError(count(body.minFormatVersion))
  }
  if (code === 'vault_unavailable' || status === 503) return new VaultUnavailableError()
  // The proxy answers 502 when the API is unreachable; 504 and 500 are equally "try again later".
  if (status === 502 || status === 504) return new VaultUnavailableError(status, code)
  return new CatalogError(status, code)
}

// ---------------------------------------------------------------- parsing

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value)
}

function malformed(what: string): CatalogError {
  return new CatalogError(502, 'malformed_response', `Malformed vault route response: ${what}`)
}

function count(value: unknown, what: string): number {
  if (typeof value !== 'number' || !Number.isSafeInteger(value) || value < 0) throw malformed(what)
  return value
}

function text(value: unknown, what: string): string {
  if (typeof value !== 'string' || value.length === 0) throw malformed(what)
  return value
}

function optionalText(value: unknown): string | null {
  return typeof value === 'string' && value.length > 0 ? value : null
}

function strings(value: unknown): string[] {
  return Array.isArray(value) ? value.filter((v): v is string => typeof v === 'string') : []
}

export function parseAccount(value: unknown): AccountResponse {
  if (!isRecord(value)) throw malformed('account')
  if (value.backend === 'firestore') {
    return { backend: 'firestore', migrationState: optionalText(value.migrationState) ?? 'none' }
  }
  if (value.documentFormat !== undefined &&
      (value.documentFormat !== 'argo-md/1' || value.fileMode === true)) throw malformed('account.documentFormat')
  if (value.backend !== 'vault') throw malformed('account.backend')
  return {
    backend: 'vault',
    migrationState: optionalText(value.migrationState) ?? 'switched',
    storageGeneration: count(value.storageGeneration, 'account.storageGeneration'),
    ...(value.documentFormat === 'argo-md/1' ? { documentFormat: 'argo-md/1' as const } : {}),
    ...(value.fileMode === true ? { fileMode: true } : {}),
    storageKind: optionalText(value.storageKind),
    vaultId: text(value.vaultId, 'account.vaultId'),
    headRevision: count(value.headRevision, 'account.headRevision'),
    headManifestSha256: optionalText(value.headManifestSha256),
    writesPaused: value.writesPaused === true,
    minFormatVersion: count(value.minFormatVersion ?? 1, 'account.minFormatVersion'),
    root: optionalText(value.root) ?? '',
  }
}

function parseRef(value: unknown): ItemRef {
  if (!isRecord(value)) throw malformed('ref')
  return {
    itemId: text(value.itemId, 'ref.itemId'),
    itemType: optionalText(value.itemType) ?? 'entry',
    parentId: optionalText(value.parentId),
    entryType: optionalText(value.entryType),
    createdAtMs: count(value.createdAtMs, 'ref.createdAtMs'),
    updatedAtMs: count(value.updatedAtMs ?? value.createdAtMs, 'ref.updatedAtMs'),
    revision: count(value.revision, 'ref.revision'),
    segmentKey: text(value.segmentKey, 'ref.segmentKey'),
    refs: strings(value.refs),
    thumbnailRef: optionalText(value.thumbnailRef),
  }
}

function parseChange(value: unknown): ChangeItem {
  if (!isRecord(value)) throw malformed('change')
  return {
    itemId: text(value.itemId, 'change.itemId'),
    itemType: text(value.itemType, 'change.itemType'),
    parentId: optionalText(value.parentId),
    entryType: optionalText(value.entryType),
    revision: count(value.revision, 'change.revision'),
    deleted: value.deleted === true,
    createdAtMs: count(value.createdAtMs, 'change.createdAtMs'),
    updatedAtMs: count(value.updatedAtMs, 'change.updatedAtMs'),
    segmentKey: text(value.segmentKey, 'change.segmentKey'),
    refs: strings(value.refs),
    flags: isRecord(value.flags) ? value.flags : {},
  }
}

// ---------------------------------------------------------------- client

export interface CatalogClientOptions {
  metadataOnly?: boolean
  /** The account (Firebase uid) this client belongs to. */
  account: string
  /** The account signed in right now, or null when signed out. */
  currentAccount: () => string | null
  /** The bearer token. Called with `true` once after a 401. */
  getToken: (forceRefresh: boolean) => Promise<string>
  /** Stable per browser and account. Sent as `X-Argo-Device-Id` with commits. */
  deviceId: string
  /** Default `/api/vault`. */
  basePath?: string
  /** Default: the global fetch. */
  fetch?: typeof fetch
  /** Aborts every request, for example when the session ends. */
  signal?: AbortSignal
}

export class CatalogClient implements CatalogApi {
  private readonly options: CatalogClientOptions
  private readonly base: string

  constructor(options: CatalogClientOptions) {
    this.options = options
    this.base = options.basePath ?? CATALOG_BASE_PATH
  }

  async getAccount(): Promise<AccountResponse> {
    return parseAccount(await this.request('GET', '/account'))
  }

  async saveFiles(body: unknown): Promise<void> {
    const reply = await this.request('POST', '/files', body, true)
    if (!isRecord(reply) || reply.committed !== true) throw malformed('files')
  }

  async commitRevision(request: CommitRequest): Promise<CommitResponse> {
    if (request.delta.length > MAX_DELTA_ROWS) {
      throw new CatalogError(400, 'invalid_request', `A commit holds at most ${MAX_DELTA_ROWS} delta rows`)
    }
    const body = await this.request('POST', '/revisions', request, true)
    if (!isRecord(body)) throw malformed('commit')
    return {
      committed: body.committed === true,
      revision: count(body.revision, 'commit.revision'),
      cursor: count(body.cursor, 'commit.cursor'),
      replayed: body.replayed === true,
    }
  }

  async changes(after: number, limit: number = DEFAULT_CHANGES_LIMIT): Promise<ChangesResponse> {
    const body = await this.request('GET', `/changes?after=${after}&limit=${limit}`)
    if (!isRecord(body) || !Array.isArray(body.items)) throw malformed('changes')
    return {
      items: body.items.map(parseChange),
      cursor: count(body.cursor, 'changes.cursor'),
      headRevision: count(body.headRevision, 'changes.headRevision'),
      hasMore: body.hasMore === true,
    }
  }

  async timeline(
    type: TimelineType,
    before: string | null = null,
    limit: number = TIMELINE_PAGE_SIZE,
  ): Promise<TimelineResponse> {
    const query = new URLSearchParams({ type, limit: String(Math.min(limit, TIMELINE_PAGE_SIZE)) })
    if (before) query.set('before', before)
    const body = await this.request('GET', `/timeline?${query.toString()}`)
    if (!isRecord(body) || !Array.isArray(body.refs)) throw malformed('timeline')
    return {
      refs: body.refs.map(parseRef),
      next: optionalText(body.next),
      headRevision: count(body.headRevision, 'timeline.headRevision'),
    }
  }

  async items(ids: string[]): Promise<ItemRef[]> {
    const out: ItemRef[] = []
    const unique = [...new Set(ids)].filter((id) => id.length > 0)
    for (let i = 0; i < unique.length; i += MAX_ITEM_IDS) {
      const query = new URLSearchParams({ ids: unique.slice(i, i + MAX_ITEM_IDS).join(',') })
      const body = await this.request('GET', `/items?${query.toString()}`)
      if (!isRecord(body) || !Array.isArray(body.refs)) throw malformed('items')
      out.push(...body.refs.map(parseRef))
    }
    return out
  }

  private assertAccount(): void {
    if (this.options.currentAccount() !== this.options.account || this.options.signal?.aborted) {
      throw new AccountChangedError()
    }
  }

  private async send(method: 'GET' | 'POST', path: string, token: string, body: unknown, device: boolean) {
    const headers: Record<string, string> = { authorization: `Bearer ${token}` }
    if (method === 'POST') {
      headers['content-type'] = 'application/json'
      headers[FORMAT_HEADER] = path === '/files' ? '2' : this.options.metadataOnly ? '3' : String(CLIENT_FORMAT_VERSION)
    }
    if (device) headers[DEVICE_HEADER] = this.options.deviceId
    const doFetch = this.options.fetch ?? fetch
    try {
      return await doFetch(`${this.base}${path}`, {
        method,
        headers,
        body: body === undefined ? undefined : JSON.stringify(body),
        signal: this.options.signal,
        cache: 'no-store',
      })
    } catch (err) {
      if (this.options.currentAccount() !== this.options.account || this.options.signal?.aborted) {
        throw new AccountChangedError()
      }
      throw new CatalogNetworkError(err instanceof Error ? err.message : undefined)
    }
  }

  markdown(body: unknown) {
    return this.request('POST', '/markdown', body)
  }

  private async request(method: 'GET' | 'POST', path: string, body?: unknown, device = false): Promise<unknown> {
    this.assertAccount()
    let token = await this.options.getToken(false)
    this.assertAccount()
    let res = await this.send(method, path, token, body, device)
    if (res.status === 401) {
      this.assertAccount()
      token = await this.options.getToken(true)
      this.assertAccount()
      res = await this.send(method, path, token, body, device)
    }
    let payload: unknown = null
    try {
      payload = await res.json()
    } catch {
      // A body that is not JSON is handled as a failed response below.
    }
    // The answer belongs to the account that asked. Drop it if that changed.
    this.assertAccount()
    if (!res.ok) throw catalogErrorFor(res.status, isRecord(payload) ? payload : {})
    return payload
  }
}
