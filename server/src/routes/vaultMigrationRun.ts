// TEMPORARY. Delete this file, its test, its two lines in src/index.ts and the
// folder src/services/vault/migrationRunner/ once every account is on its vault.
//
// The server-side account migration, mounted at /v1/vault/migration/run.
//
//   POST  { dataKey: <base64 of the 32-byte account data key>, dryRun?: boolean }
//         202 { runId, state }
//         Starts a run, continues an interrupted one, or answers with the run
//         that is already working for this account.
//         400 invalid_request, data_key_rejected, data_key_unverifiable
//         403 migration_not_allowed
//         409 already_on_vault
//         503 vault_unavailable, migration_busy (another account's run is working)
//   GET   { runId, state, stage, done, total, error, dryRun }
//         state: idle | running | interrupted | done | failed
//
// The data key arrives only in the POST body. This router is mounted before the
// application's JSON parser and parses that body itself, takes the key out of
// the parsed object at once and never passes an error object, a request or a
// body to a logger. Its own error handler answers without logging.

import { Router, json, type NextFunction, type Request, type Response } from 'express'
import admin from 'firebase-admin'
import type { Pool } from 'pg'
import { config } from '../config'
import { journalPool } from '../db/journalDb'
import { db, firebaseAuth } from '../middleware/firebaseAuth'
import { s3 } from '../services/s3'
import { SqlCatalogStore, type CatalogStore } from '../services/vault/catalogStore'
import { createFirestoreFence } from '../services/vault/migrationState'
import { decodeDataKey } from '../services/vault/migrationRunner/dataKey.ts'
import { MigrationRunner } from '../services/vault/migrationRunner/runner.ts'
import type { AdminFirestore } from '../services/vault/migrationRunner/adminReader.ts'
import { VaultHttpError } from '../services/vault/sync'

/** A key and a flag: far below this. Anything larger is refused before it is parsed. */
const MAX_BODY_BYTES = 1024

let sqlStore: { pool: Pool; store: CatalogStore } | null = null

function defaultStore(): CatalogStore | null {
  const pool = journalPool()
  if (!pool) return null
  if (sqlStore?.pool !== pool) sqlStore = { pool, store: new SqlCatalogStore(pool) }
  return sqlStore.store
}

let defaultRunner: MigrationRunner | null = null

function productionRunner(): MigrationRunner {
  defaultRunner ??= new MigrationRunner({
    getStore: defaultStore,
    enrollmentCheck: async uid => {
      const store = defaultStore()
      if (!(store instanceof SqlCatalogStore)) throw new VaultHttpError(503, 'vault_unavailable')
      return store.enrollmentCheck(uid)
    },
    fence: createFirestoreFence(db),
    allowList: null, // Runner is bound to the authenticated owner.
    firestore: db as unknown as AdminFirestore,
    sdk: {
      documentId: () => admin.firestore.FieldPath.documentId(),
      timestampFromMillis: (ms) => admin.firestore.Timestamp.fromMillis(ms),
    },
    s3,
    bucket: config.AWS_S3_BUCKET,
  })
  return defaultRunner
}

function refuse(res: Response, err: unknown): void {
  if (err instanceof VaultHttpError) {
    res.status(err.status).json({ error: err.code })
    return
  }
  // The name only. Nothing of the request, and no message.
  console.error('[vault-migration] request failed:', err instanceof Error ? err.name : 'Error')
  res.status(500).json({ error: 'internal_error' })
}

export function createVaultMigrationRunRouter(deps: { runner?: MigrationRunner } = {}): Router {
  const runner = (): MigrationRunner => deps.runner ?? productionRunner()
  const router = Router()
  router.use(firebaseAuth)

  router.get('/', async (req: Request, res: Response) => {
    res.setHeader('cache-control', 'no-store')
    try {
      res.json(await runner().status((req as any).uid as string))
    } catch (err) {
      refuse(res, err)
    }
  })

  router.post('/', json({ limit: MAX_BODY_BYTES }), async (req: Request, res: Response) => {
    res.setHeader('cache-control', 'no-store')
    const uid = (req as any).uid as string
    const body: unknown = req.body
    // Take the key out of the request before anything else can look at it.
    req.body = undefined
    let key: Buffer | null = null
    let dryRun: unknown
    if (typeof body === 'object' && body !== null && !Array.isArray(body)) {
      const fields = body as Record<string, unknown>
      key = decodeDataKey(fields.dataKey)
      dryRun = fields.dryRun
      delete fields.dataKey
    }
    try {
      runner().check(uid)
      if (!key || (dryRun !== undefined && typeof dryRun !== 'boolean')) throw new VaultHttpError(400, 'invalid_request')
      const owned = key
      key = null
      const view = await runner().start(uid, owned, dryRun === true)
      res.status(202).json({ runId: view.runId, state: view.state })
    } catch (err) {
      refuse(res, err)
    } finally {
      key?.fill(0)
    }
  })

  // A body that does not parse, or is too large. The parser's error object holds
  // the raw body, so it is dropped here and never reaches the application's handler.
  router.use((_err: unknown, _req: Request, res: Response, _next: NextFunction) => {
    if (!res.headersSent) res.status(400).json({ error: 'invalid_request' })
  })

  return router
}

export const vaultMigrationRunRouter = createVaultMigrationRunRouter()
