import { filePage } from '../services/vault/fileIndex'
import { objectWriter } from '../services/vault/itemFiles'
import { classifyVaultKey } from '../services/vault/objectUrls'
import { Router, Request, Response, NextFunction, RequestHandler } from 'express'
import type { Pool } from 'pg'
import type { S3Client } from '@aws-sdk/client-s3'
import { config } from '../config'
import { s3 } from '../services/s3'
import { saveVault } from '../services/vault/save'
import { markdownRequest, prepareMarkdown } from '../services/vault/markdownStorage'
import { journalPool } from '../db/journalDb'
import { firebaseAuth, db } from '../middleware/firebaseAuth'
import { forgetAccountBackend } from '../services/vault/accountBackend'
import { SqlCatalogStore, type CatalogStore } from '../services/vault/catalogStore'
import {
  createFirestoreFence,
  parseMigrationRequest,
  runMigrationAction,
  type JournalStoreFence,
} from '../services/vault/migrationState'
import {
  VAULT_UNAVAILABLE,
  accountResponse,
  authorizeObjectUrls,
  changesResponse,
  parseChangesQuery,
  parseCommit,
  readDeviceId,
  readFormatVersion,
  parseItemIds,
  parseTimelineQuery,
  refResponse,
  timelineResponse,
  toHttpError,
} from '../services/vault/sync'
import { createVaultObjectUrlsHandler } from './vaultObjects'

/**
 * The portable journal vault API, mounted at /v1/vault.
 *
 *   GET  /account      account state (503 without a configured catalog)
 *   POST /object-urls  signed URLs for the caller's vault objects
 *   POST /revisions    commit one revision and its catalog delta
 *   GET  /changes      catalog rows changed after a cursor
 *   GET  /timeline     newest-first refs of one item type
 *   GET  /items        refs by ID, for search hits
 *   POST /migration    migration state machine
 *
 * Every route runs behind firebaseAuth and the owner is always the uid of the
 * token. With JOURNAL_DATABASE_URL unset, every route returns 503.
 */

export interface VaultRouterDeps {
  /** The catalog, or null when no database is configured. Read on every request. */
  getStore?: () => CatalogStore | null
  fence?: JournalStoreFence
  /** Explicit test harness access to the low-level state machine. */
  migrationAllowList?: ReadonlySet<string>
  /** Passed through to the object URL router (tests). */
  s3Client?: S3Client
  bucket?: string
}

let sqlStore: { pool: Pool; store: CatalogStore } | null = null

function defaultStore(): CatalogStore | null {
  const pool = journalPool()
  if (!pool) return null
  if (sqlStore?.pool !== pool) sqlStore = { pool, store: new SqlCatalogStore(pool) }
  return sqlStore.store
}

type Handler = (req: Request, res: Response, store: CatalogStore, uid: string) => Promise<void>

/** Migration actions that change which store an account is on, or whether it accepts writes. */
const BACKEND_CHANGING_ACTIONS: ReadonlySet<string> = new Set(['fence', 'switch', 'rollback', 'fail'])

export function createVaultRouter(deps: VaultRouterDeps = {}): Router {
  const getStore = deps.getStore ?? defaultStore
  const fence = deps.fence ?? createFirestoreFence(db)
  // Only the server runner may authorize a production switch or write before verification.
  const allowList = deps.migrationAllowList ?? new Set<string>()

  function fail(res: Response, route: string, err: unknown): void {
    const mapped = toHttpError(err)
    if (mapped) {
      res.status(mapped.status).json(mapped.body)
      return
    }
    // Name and code only. A driver message can quote row values.
    console.error(`[vault] ${route} failed:`, (err as any)?.name ?? 'Error', (err as any)?.code ?? '')
    res.status(500).json({ error: 'internal_error' })
  }

  /** Wraps a handler that needs the catalog: 503 without one, mapped errors otherwise. */
  function withStore(route: string, handler: Handler): RequestHandler {
    return async (req, res) => {
      const store = getStore()
      if (!store) {
        res.status(VAULT_UNAVAILABLE.status).json(VAULT_UNAVAILABLE.body)
        return
      }
      try {
        await handler(req, res, store, (req as any).uid as string)
      } catch (err) {
        fail(res, route, err)
      }
    }
  }

  const router = Router()
  router.use(firebaseAuth)

  // The object URL handler of the vault object service, with the catalog as its
  // authorize hook. Without a catalog it is unavailable like the other routes.
  router.post(
    '/object-urls',
    (_req: Request, res: Response, next: NextFunction) => {
      if (getStore()) return next()
      res.status(VAULT_UNAVAILABLE.status).json(VAULT_UNAVAILABLE.body)
    },
    createVaultObjectUrlsHandler({
      client: deps.s3Client,
      bucket: deps.bucket,
      authorize: async (uid, storageGeneration, req) => {
        const store = getStore()
        if (!store) throw { httpStatus: VAULT_UNAVAILABLE.status, body: VAULT_UNAVAILABLE.body }
        await authorizeObjectUrls(store, allowList, uid, storageGeneration, req)
        if (store instanceof SqlCatalogStore && Array.isArray(req.body?.objects)) {
          const keys = req.body.objects.map((r: any) => r?.key).filter((k: unknown) => classifyVaultKey(k) === 'itemFile')
          if (keys.length) await store.flushFiles(uid, keys, objectWriter(deps.s3Client ?? s3, deps.bucket ?? config.AWS_S3_BUCKET, uid), true)
        }
      },
    }),
  )

  router.get('/account', async (req: Request, res: Response) => {
    const store = getStore()
    if (!store) {
      res.status(503).json({ error: 'vault_unavailable' })
      return
    }
    const uid = (req as any).uid as string
    try {
      // An owner may use the checked runner without access to its internal actions.
      const body = accountResponse(uid, await store.getAccount(uid))
      if (body.backend === 'vault' && body.storageKind === 'argo_s3' && !body.documentFormat) {
        body.supportsSave = true
        body.supportsCallSave = true
      }
      res.json({ ...body, migrationAllowed: body.backend === 'firestore' && (deps.migrationAllowList === undefined || allowList.has(uid)) })
    } catch (err) {
      fail(res, 'account', err)
    }
  })

  router.post('/markdown', withStore('markdown', async (req, res, store, uid) => {
    if (!(store instanceof SqlCatalogStore)) {
      res.status(503).json(VAULT_UNAVAILABLE.body)
      return
    }
    const action = req.body?.op === "copyMedia" || req.body?.op === "stageDocument" || req.body?.op === "stageIndex" ? prepareMarkdown : markdownRequest
    res.json(await action(store, deps.s3Client ?? s3, deps.bucket ?? config.AWS_S3_BUCKET, uid, req.body))
  }))

  router.post('/index', withStore('index', async (req, res, store, uid) => {
    const filter = filePage.safeParse(req.body)
    if (!filter.success) { res.status(400).json({ error: 'invalid_filter' }); return }
    if (!(store instanceof SqlCatalogStore)) {
      res.status(503).json({ error: 'vault_unavailable' })
      return
    }
    const rows = await store.findFiles(uid, filter.data)
    res.json({ files: rows.slice(0, 100), next: rows.length > 100 ? rows[99].itemId : null })
  }))

  router.post('/files', withStore('files', async (req, res, store, uid) => {
    readDeviceId(req.headers)
    if (readFormatVersion(req.headers) !== 2) {
      res.status(426).json({ error: 'client_update_required', minFormatVersion: 2 })
      return
    }
    if (!(store instanceof SqlCatalogStore)) {
      res.status(503).json({ error: 'vault_unavailable' })
      return
    }
    res.json(await store.saveFiles(uid, req.body, objectWriter(deps.s3Client ?? s3, deps.bucket ?? config.AWS_S3_BUCKET, uid)))
  }))

  router.post('/save', withStore('save', async (req, res, store, uid) => {
    const input = parseCommit(req.body, req.headers)
    res.json(await saveVault(store, uid, input, req.body, deps.s3Client ?? s3, deps.bucket ?? config.AWS_S3_BUCKET))
  }))

  router.post('/revisions', withStore('revisions', async (req, res, store, uid) => {
    res.json(await store.commitRevision(uid, parseCommit(req.body, req.headers)))
  }))

  router.get('/changes', withStore('changes', async (req, res, store, uid) => {
    res.json(changesResponse(await store.listChanges(uid, parseChangesQuery(req.query))))
  }))

  router.get('/timeline', withStore('timeline', async (req, res, store, uid) => {
    res.json(timelineResponse(await store.listTimeline(uid, parseTimelineQuery(req.query))))
  }))

  router.get('/items', withStore('items', async (req, res, store, uid) => {
    const items = await store.getItems(uid, parseItemIds(req.query))
    res.json({ refs: items.map(refResponse) })
  }))

  router.post('/migration', withStore('migration', async (req, res, store, uid) => {
    const request = parseMigrationRequest(req.body)
    let outcome
    try {
      outcome = await runMigrationAction({ store, fence, allowList }, uid, request)
    } finally {
      // The account's backend is cached for other routes' permission checks.
      // An action that can move the account drops that answer, whether it
      // succeeded or stopped part way, so the next check reads the catalog.
      if (BACKEND_CHANGING_ACTIONS.has(request.action)) forgetAccountBackend(uid)
    }
    const body = {
      ...accountResponse(uid, outcome.account),
      runId: outcome.run.runId,
      runState: outcome.run.state,
    }
    if (outcome.reconcileRequired) {
      res.status(409).json({ error: 'reconcile_required', ...body })
      return
    }
    res.json(body)
  }))

  return router
}

export const vaultRouter = createVaultRouter()
