// An in-process API for the migrator: the two routes it calls, wired exactly
// as server/src/routes/vault.ts wires them, on the in-memory catalog store.
// The route file itself needs the server's config and Firebase Admin, so the
// few lines of glue are repeated here; every rule comes from the P5 modules.

import { MemoryObjectStore, PreconditionFailedError, type PutCondition } from '../../../argo-vault/src/index.ts'
import { MigrationApiError, type MigrationApi, type MigrationObjectStore, type MigrationRequest, type RevisionCommit } from '../../src/index.ts'
import { loadP5, type P5 } from './p5.ts'

const HEADERS = { 'x-argo-vault-format': '1', 'x-argo-device-id': 'test-device' }

export interface TestServer {
  p5: P5
  api: MigrationApi
  /** The catalog, for assertions and for acting as another client. */
  catalog: any // eslint-disable-line @typescript-eslint/no-explicit-any
  /** Every value written to users/{uid}.journalStore, in order. */
  fenceLog: string[]
  /** Actions and commits the API received, in order. */
  calls: string[]
  account(): Promise<Record<string, unknown>>
  run(runId: string): Promise<{ state: string; checkpoint: Record<string, unknown>; sourceCounts: unknown; vaultCounts: unknown } | null>
  /** The object store as the object URL route exposes it to a migrator of this run. */
  gate(store: MemoryObjectStore, runId: string): GatedStore
  /** Throw from here to make a call fail before the server sees it. */
  before: ((call: string, body: MigrationRequest | RevisionCommit) => void) | null
  /** Throw from here to lose the response of a call the server completed. */
  after: ((call: string) => void) | null
}

export interface GatedStore extends MigrationObjectStore {
  /** Keys written through the gate. */
  written: string[]
  heads: number
  /** Throw from here to fail a put before it happens. */
  beforePut: ((key: string) => void) | null
}

export async function createTestServer(uid: string, options: { allowed?: boolean } = {}): Promise<TestServer> {
  const p5 = await loadP5()
  const catalog = new p5.MemoryCatalogStore()
  const fenceLog: string[] = []
  const fence = {
    setJournalStore: async (_uid: string, value: string): Promise<void> => {
      fenceLog.push(value)
    },
  }
  const allowList = new Set(options.allowed === false ? [] : [uid])
  const calls: string[] = []

  const refuse = (err: unknown): never => {
    const mapped = p5.toHttpError(err)
    if (mapped) throw new MigrationApiError(mapped.status, String(mapped.body.error), mapped.body)
    throw err
  }
  const json = <T>(value: T): T => JSON.parse(JSON.stringify(value)) as T

  const server: TestServer = {
    p5,
    catalog,
    fenceLog,
    calls,
    before: null,
    after: null,
    account: async () => p5.accountResponse(uid, await catalog.getAccount(uid)),
    run: (runId) => catalog.getMigrationRun(uid, runId),
    api: {
      async migration(request) {
        server.before?.(request.action, request)
        calls.push(request.action)
        let body: Record<string, unknown>
        let reconcile = false
        try {
          const outcome = await p5.runMigrationAction({ store: catalog, fence, allowList }, uid, p5.parseMigrationRequest(json(request)))
          body = { ...p5.accountResponse(uid, outcome.account), runId: outcome.run.runId, runState: outcome.run.state }
          reconcile = outcome.reconcileRequired
        } catch (err) {
          return refuse(err)
        }
        if (reconcile) throw new MigrationApiError(409, 'reconcile_required', body)
        server.after?.(request.action)
        return body as never
      },
      async commitRevision(commit) {
        server.before?.('revisions', commit)
        calls.push(`revisions:${commit.revision}`)
        let result
        try {
          result = await catalog.commitRevision(uid, p5.parseCommit(json(commit), HEADERS))
        } catch (err) {
          return refuse(err)
        }
        server.after?.('revisions')
        return result
      },
    },
    gate(store, runId) {
      const gated: GatedStore = {
        written: [],
        heads: 0,
        beforePut: null,
        get: (key) => store.get(key),
        list: (prefix) => store.list(prefix),
        async head(key) {
          gated.heads++
          const found = await store.get(key)
          return found ? { bytes: found.bytes.length } : null
        },
        async put(key: string, bytes: Uint8Array, condition?: PutCondition) {
          // The route signs a put only under vault/. Existing media is read, never written.
          if (!key.startsWith('vault/')) throw new Error(`object route refuses a put of ${key}`)
          try {
            await p5.authorizeObjectUrls(catalog, allowList, uid, undefined, {
              body: { objects: [{ key, op: 'put' }], migrationRunId: runId },
              headers: HEADERS,
            })
          } catch (err) {
            const refusal = err as { httpStatus?: number; body?: { error?: string } }
            if (typeof refusal?.httpStatus === 'number') {
              throw new MigrationApiError(refusal.httpStatus, String(refusal.body?.error ?? 'refused'), refusal.body ?? {})
            }
            throw err
          }
          gated.beforePut?.(key)
          // The route signs every immutable object with If-None-Match: *.
          const immutable = key !== 'vault/current'
          const effective = immutable ? { ifNoneMatch: '*' as const } : condition
          if (!immutable && !condition?.ifMatch && !condition?.ifNoneMatch) throw new PreconditionFailedError(key)
          const result = await store.put(key, bytes, effective)
          gated.written.push(key)
          return result
        },
      }
      return gated
    },
  }
  return server
}
