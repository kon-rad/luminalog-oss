// The two API routes the migrator calls, as an interface so tests can put the
// server's own rules behind it, and an HTTP client for the web app.
//
//   POST /v1/vault/migration  { action, runId, checkpoint?, counts?, storageKind?, error? }
//   POST /v1/vault/revisions  one committed vault revision and its catalog delta
//
// Before the switch the account is on storage generation 0. Every commit names
// the migration run, which is what lets it through the fence.

import type { CatalogDeltaItem } from './mapping.ts'

export type MigrationActionName = 'start' | 'checkpoint' | 'counts' | 'fence' | 'switch' | 'rollback' | 'fail'

export type RunState = 'none' | 'copying' | 'verifying' | 'fenced' | 'switched' | 'rolled_back' | 'failed'

export interface MigrationRequest {
  action: MigrationActionName
  runId: string
  checkpoint?: Record<string, unknown>
  counts?: { source: Record<string, unknown>; vault: Record<string, unknown> }
  storageKind?: 'argo_s3' | 'user_s3'
  error?: string
}

export interface MigrationStatus {
  backend: 'firestore' | 'vault'
  migrationState: RunState
  storageGeneration?: number
  vaultId?: string | null
  headRevision?: number
  headManifestSha256?: string | null
  writesPaused?: boolean
  runId: string
  runState: RunState
}

export interface RevisionCommit {
  operationId: string
  storageGeneration: number
  expectedPredecessor: number
  revision: number
  manifestKey: string
  manifestSha256: string
  migrationRunId: string
  delta: CatalogDeltaItem[]
}

export interface RevisionResult {
  committed: true
  revision: number
  cursor: number
  replayed: boolean
}

export interface MigrationApi {
  migration(request: MigrationRequest): Promise<MigrationStatus>
  commitRevision(commit: RevisionCommit): Promise<RevisionResult>
}

/** The API refused or failed. `code` is the route's stable `error` value. */
export class MigrationApiError extends Error {
  readonly status: number
  readonly code: string
  readonly body: Record<string, unknown>
  constructor(status: number, code: string, body: Record<string, unknown> = {}) {
    super(`migration API: ${code} (${status})`)
    this.name = 'MigrationApiError'
    this.status = status
    this.code = code
    this.body = body
  }
}

export function isNotAllowed(err: unknown): boolean {
  return err instanceof MigrationApiError && err.status === 403
}

export const VAULT_FORMAT_HEADER = 'X-Argo-Vault-Format'
export const DEVICE_ID_HEADER = 'X-Argo-Device-Id'

export interface HttpMigrationApiOptions {
  getToken: (forceRefresh: boolean) => Promise<string>
  deviceId: string
  /** Default `/api/vault/migration`. */
  migrationPath?: string
  /** Default `/api/vault/revisions`, the route every vault client commits through. */
  revisionsPath?: string
  fetch?: typeof fetch
}

export function createHttpMigrationApi(options: HttpMigrationApiOptions): MigrationApi {
  const doFetch = options.fetch ?? ((input, init) => fetch(input, init))
  const post = async <T>(path: string, body: unknown): Promise<T> => {
    const send = async (forceRefresh: boolean): Promise<Response> =>
      doFetch(path, {
        method: 'POST',
        headers: {
          authorization: `Bearer ${await options.getToken(forceRefresh)}`,
          'content-type': 'application/json',
          [VAULT_FORMAT_HEADER]: '1',
          [DEVICE_ID_HEADER]: options.deviceId,
        },
        body: JSON.stringify(body),
        cache: 'no-store',
      })
    let res = await send(false)
    if (res.status === 401) res = await send(true)
    let payload: Record<string, unknown> = {}
    try {
      const parsed: unknown = await res.json()
      if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) payload = parsed as Record<string, unknown>
    } catch {
      // A body that is not JSON is reported by status below.
    }
    if (!res.ok) {
      throw new MigrationApiError(res.status, typeof payload.error === 'string' ? payload.error : `http_${res.status}`, payload)
    }
    return payload as T
  }
  return {
    migration: (request) => post<MigrationStatus>(options.migrationPath ?? '/api/vault/migration', request),
    commitRevision: (commit) => post<RevisionResult>(options.revisionsPath ?? '/api/vault/revisions', commit),
  }
}
