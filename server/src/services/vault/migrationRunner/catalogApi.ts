// TEMPORARY (vault migration runner). Delete with the rest of this folder.
//
// The two API routes the migrator calls, served in process: the same
// `runMigrationAction` and the same catalog commit that POST /v1/vault/migration
// and POST /v1/vault/revisions run, so run states, counts verification, the
// fence, the delta and the switch behave exactly as they do for a client.
//
// The migrator's full checkpoint rides inside the checkpoint the catalog keeps
// for the run (`runner`), which is what lets a run continue after a restart of
// the API without reading its collections again. It holds IDs, counts and
// reasons only.

import { createHash } from 'node:crypto'
import { forgetAccountBackend } from '../accountBackend'
import type { CatalogStore, JsonObject, MigrationRun } from '../catalogStore'
import { parseMigrationRequest, runMigrationAction, type JournalStoreFence } from '../migrationState'
import { DEVICE_HEADER, FORMAT_HEADER, accountResponse, authorizeObjectUrls, parseCommit, toHttpError } from '../sync'
import {
  MigrationApiError,
  type CheckpointStore,
  type MigrationApi,
  type MigrationCheckpoint,
  type MigrationStatus,
} from './pkg.ts'

export const RUNNER_DEVICE_ID = 'server-migration'
/** The vault format this runner writes. */
export const RUNNER_FORMAT_VERSION = 1
const HEADERS = { [FORMAT_HEADER]: String(RUNNER_FORMAT_VERSION), [DEVICE_HEADER]: RUNNER_DEVICE_ID }

const BACKEND_CHANGING: ReadonlySet<string> = new Set(['fence', 'switch', 'rollback', 'fail'])

/** Run states a run can still continue from. */
export const UNFINISHED: ReadonlySet<string> = new Set(['copying', 'verifying', 'fenced'])

export const MAX_RUNS_PER_ACCOUNT = 50

/**
 * The ID of this account's nth server run. It depends on the account and the
 * attempt only, so a restarted API finds the run again without a new table or a
 * new column: it asks the catalog for run 1, 2, 3 until one is missing.
 */
export function serverRunId(uid: string, attempt: number): string {
  const hex = createHash('sha256').update(`argo-vault-server-run|${uid}|${attempt}`).digest('hex')
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-4${hex.slice(13, 16)}-8${hex.slice(17, 20)}-${hex.slice(20, 32)}`
}

/** The newest server run of the account, and how many there are. */
export async function latestServerRun(
  store: CatalogStore, uid: string,
): Promise<{ run: MigrationRun | null; attempts: number }> {
  let run: MigrationRun | null = null
  let attempts = 0
  while (attempts < MAX_RUNS_PER_ACCOUNT) {
    const next = await store.getMigrationRun(uid, serverRunId(uid, attempts + 1))
    if (!next) break
    run = next
    attempts++
  }
  return { run, attempts }
}

export interface CatalogApiDeps {
  store: CatalogStore
  fence: JournalStoreFence
  allowList: ReadonlySet<string>
  uid: string
  runId: string
  /** Called after an action the catalog accepted. */
  onAction?: (action: string, checkpoint?: MigrationCheckpoint | null) => void
}

function refuse(err: unknown): never {
  const mapped = toHttpError(err)
  if (mapped) throw new MigrationApiError(mapped.status, String(mapped.body.error), mapped.body)
  throw err
}

const plain = <T>(value: T): T => JSON.parse(JSON.stringify(value)) as T

export interface CatalogApi {
  api: MigrationApi
  checkpoints: CheckpointStore
  /** The catalog's writable check for one object write, as the object URL route makes it. */
  authorizePut(key: string): Promise<void>
}

export function createCatalogApi(deps: CatalogApiDeps): CatalogApi {
  const { store, fence, allowList, uid, runId } = deps
  let held: MigrationCheckpoint | null = null

  const api: MigrationApi = {
    async migration(request) {
      const body = plain(request) as unknown as Record<string, unknown>
      // The migrator sends a reduced checkpoint. The full one goes with it.
      if (request.action === 'checkpoint' && held) body.checkpoint = { ...(body.checkpoint as JsonObject), runner: plain(held) }
      let outcome
      try {
        outcome = await runMigrationAction({ store, fence, allowList }, uid, parseMigrationRequest(body))
      } catch (err) {
        return refuse(err)
      } finally {
        if (BACKEND_CHANGING.has(request.action)) forgetAccountBackend(uid)
      }
      const status = {
        ...accountResponse(uid, outcome.account),
        runId: outcome.run.runId,
        runState: outcome.run.state,
      } as unknown as MigrationStatus
      if (outcome.reconcileRequired) throw new MigrationApiError(409, 'reconcile_required', status as never)
      deps.onAction?.(request.action, request.action === 'checkpoint' ? held : undefined)
      return status
    },
    async commitRevision(commit) {
      try {
        return await store.commitRevision(uid, parseCommit(plain(commit), HEADERS))
      } catch (err) {
        return refuse(err)
      }
    },
  }

  const checkpoints: CheckpointStore = {
    async load() {
      const run = await store.getMigrationRun(uid, runId)
      const saved = (run?.checkpoint as { runner?: MigrationCheckpoint } | undefined)?.runner
      held = saved && saved.v === 1 && typeof saved.vaultId === 'string' ? saved : null
      deps.onAction?.('load', held)
      return held ? plain(held) : null
    },
    // Written to the catalog by the `checkpoint` action the migrator sends next.
    async save(_uid, checkpoint) {
      held = plain(checkpoint)
    },
    async clear() {
      held = null
    },
  }

  return {
    api,
    checkpoints,
    async authorizePut(key) {
      try {
        await authorizeObjectUrls(store, allowList, uid, undefined, {
          body: { objects: [{ key, op: 'put' }], migrationRunId: runId },
          headers: HEADERS,
        })
      } catch (err) {
        const refusal = err as { httpStatus?: unknown; body?: { error?: unknown } }
        if (typeof refusal?.httpStatus === 'number') {
          throw new MigrationApiError(refusal.httpStatus, String(refusal.body?.error ?? 'refused'), {})
        }
        throw err
      }
    },
  }
}
