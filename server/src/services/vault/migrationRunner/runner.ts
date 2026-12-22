// TEMPORARY (vault migration runner). Delete with the rest of this folder.
//
// Runs one account's migration from Firestore to its vault inside the API
// process, so that no client has to. It is the migrator of
// `packages/argo-vault-migrate`, unchanged, with three server-side inputs:
//
//   Firestore   the Admin SDK, read-only and page by page (adminReader.ts)
//   objects     the API's S3 client with the object URL route's rules (s3Store.ts)
//   catalog     the migration actions and commits of the vault routes (catalogApi.ts)
//
// One call runs copy, verify, fence, delta, verify and switch. There is no
// confirmation in the middle. A failure before the switch fails or rolls back
// the run, clears the fence and leaves the originals available for a retry.
// Nothing in Firestore is written apart from the server-owned fence field.
//
// At most one run exists in this process at a time, and one per account. The
// only state kept between requests is the job below. Everything a run needs to
// continue after a restart is in the catalog: the run row and its checkpoint.
//
// The data key is imported as a non-extractable key and the bytes are zeroed at
// once. The key object lives in the job's closure until the run ends. It is
// never logged, stored or put in an error.

import { randomUUID } from 'node:crypto'
import type { S3Client } from '@aws-sdk/client-s3'
import { forgetAccountBackend } from '../accountBackend'
import type { CatalogStore, MigrationRun } from '../catalogStore'
import type { JournalStoreFence } from '../migrationState'
import { VaultHttpError, toHttpError } from '../sync'
import { createAdminReader, type AdminFirestore, type AdminSdk } from './adminReader.ts'
import { UNFINISHED, createCatalogApi, latestServerRun, serverRunId, MAX_RUNS_PER_ACCOUNT, RUNNER_DEVICE_ID } from './catalogApi.ts'
import { verifyDataKey } from './dataKey.ts'
import {
  MigrationApiError,
  MigrationNotAllowed,
  MigrationRunFinished,
  collectionFor,
  createMigrator,
  importDek,
  type FirestoreReader,
  type MigrationCheckpoint,
  type MigrationReport,
  type ProgressEvent,
  type SourceCollection,
} from './pkg.ts'
import { StorageError, createS3VaultStore } from './s3Store.ts'

export type RunState = 'idle' | 'running' | 'interrupted' | 'done' | 'failed'

export const RUN_STAGES = [
  'starting', 'copying_entries', 'copying_conversations', 'copying_messages', 'copying_profile',
  'copying_reports', 'copying_memories', 'verifying', 'fencing', 'copying_changes', 'switching',
] as const
export type RunStage = (typeof RUN_STAGES)[number]

/** The answer of GET /v1/vault/migration/run. */
export interface RunView {
  /** Null only when the account has no run. */
  runId: string | null
  state: RunState
  stage: RunStage
  /** Documents handled in the current stage. */
  done: number
  /** Documents the current stage has to handle, or 0 when that is not known. */
  total: number
  /** A short plain sentence, or null. */
  error: string | null
  dryRun: boolean
}

export interface RunnerTuning {
  pageSize?: number
  recordsPerCommit?: number
  sampleSize?: number
  headConcurrency?: number
  maxMissingMedia?: number
}

export interface RunnerDeps {
  /** The catalog, or null when no database is configured. Read on every call. */
  getStore: () => CatalogStore | null
  fence: JournalStoreFence
  enrollmentCheck?: (uid: string) => Promise<unknown>
  allowList: ReadonlySet<string> | null
  firestore: AdminFirestore
  sdk: AdminSdk
  s3: S3Client
  bucket: string
  now?: () => number
  tuning?: RunnerTuning
  /** Tests: sees every progress event of a run. */
  onProgress?: (event: ProgressEvent, view: RunView) => void | Promise<void>
}

interface Job {
  uid: string
  view: RunView
  abort: AbortController
  finished: Promise<void>
  /** Firestore reads of this process for this run, the key check and stage totals included. */
  reads: number
  /** Objects written to storage. */
  puts: number
  /** The fence is up: every read from here on belongs to the final delta. */
  fenced: boolean
  /** Source counts of the checkpoint the run continued from, or last saved. */
  counted: MigrationCheckpoint['source'] | null
}

// ---------------------------------------------------------------- plain words

const BLOCKER_SENTENCES: Record<string, string> = {
  quarantine: 'Some documents could not be read with this key or have a shape the migration does not know.',
  refused_media_key: 'Some documents name a media file the vault could not serve.',
  pending_recording: 'A call recording is still uploading. Try again when it has finished.',
  no_recovery_slot: 'This account has no recovery code yet. Set one up in the app, then try again.',
  unmapped_collection: 'This account holds data the migration cannot move yet.',
  uncountable_collection: 'This account holds data the migration cannot check yet.',
  vault_verify: 'The copy in the vault did not pass its integrity check.',
  count_mismatch: 'The copy does not hold the same number of items as the account.',
  message_order: 'A conversation in the copy is not in the right order.',
  missing_media: 'Some media files of this account are missing from storage.',
  sample_decrypt: 'Part of the copy could not be opened again.',
}

const NOT_SWITCHED = 'The account was not switched. Your originals are preserved. Retry to open your journal.'

const ERROR_SENTENCES: [RegExp, string][] = [
  [/migration_not_allowed/, 'Migration is not available for this account.'],
  [/vault_unavailable/, 'The journal database could not be reached.'],
  [/fence_unavailable/, 'Saving from older app versions could not be paused.'],
  [/reconcile_required/, 'This account has already saved to its vault and cannot be moved back automatically.'],
  [/migration_counts/, 'The final counts of the account and its vault did not match.'],
  [/migration_state|writes_paused/, 'Another migration step holds this account.'],
  [/predecessor_mismatch|stale_generation|The vault is at revision/, 'The vault in storage and the journal database disagree about the latest revision.'],
  [/different ID than the one the API assigned/, 'Storage already holds a vault that does not belong to this account run.'],
  [/StorageError|storage \w+/, 'Storage did not answer as expected.'],
  [/ROLLBACK DID NOT COMPLETE/, 'The run failed and saving could not be reopened yet. Run the migration again to finish it.'],
]

/** A short sentence for a blocked or failed run. Never quotes the technical text. */
export function plainError(codes: string[], detail: string | null | undefined): string {
  for (const code of codes) {
    const sentence = BLOCKER_SENTENCES[code]
    if (sentence) return `${sentence} ${NOT_SWITCHED}`
  }
  const text = detail ?? ''
  const blocked = /^blocked: ([a-z_, ]+)/.exec(text)
  if (blocked) {
    for (const code of blocked[1]!.split(',').map((c) => c.trim())) {
      const sentence = BLOCKER_SENTENCES[code]
      if (sentence) return `${sentence} ${NOT_SWITCHED}`
    }
  }
  for (const [pattern, sentence] of ERROR_SENTENCES) if (pattern.test(text)) return `${sentence} ${NOT_SWITCHED}`
  return `The migration stopped on an unexpected error. ${NOT_SWITCHED}`
}

// ---------------------------------------------------------------- stages

type CopyStage = Extract<RunStage, `copying_${string}`>

function stageForPath(path: string, uid: string): CopyStage | null {
  if (path === 'journals') return 'copying_entries'
  if (path === 'chats') return 'copying_conversations'
  if (/^chats\/[^/]+\/messages$/.test(path)) return 'copying_messages'
  if (path === `dailyReports/${uid}/days` || path.startsWith(`dailyEncouragements/${uid}/`)) return 'copying_reports'
  if (path.startsWith(`userFacts/${uid}/`)) return 'copying_memories'
  return null
}

function totalsFor(stage: CopyStage, uid: string): SourceCollection[] {
  switch (stage) {
    case 'copying_entries':
      return [collectionFor('journals', uid)]
    case 'copying_conversations':
      return [collectionFor('chats', uid)]
    case 'copying_reports':
      return [collectionFor('dailyReports', uid), collectionFor('encouragements', uid), collectionFor('mirrorInputs', uid)]
    case 'copying_memories':
      return [collectionFor('facts', uid), collectionFor('factState', uid)]
    default:
      // Messages are spread over one collection per conversation: no total.
      return []
  }
}

/** Where an unfinished run stands, from its row in the catalog. */
function stageOfRun(run: MigrationRun): { stage: RunStage; done: number } {
  if (run.state === 'fenced') return { stage: 'copying_changes', done: 0 }
  if (run.state === 'verifying') return { stage: 'fencing', done: 0 }
  const cp = (run.checkpoint as { runner?: MigrationCheckpoint }).runner
  if (!cp) return { stage: 'starting', done: 0 }
  if (cp.phase === 'copied') return { stage: 'verifying', done: 0 }
  if (!cp.done.user) return { stage: 'copying_profile', done: 0 }
  if (!cp.done.journals) return { stage: 'copying_entries', done: cp.source.entry }
  if (!cp.done.chats) return { stage: 'copying_conversations', done: cp.source.conversation }
  if (!cp.done.dailyReports || !cp.done.encouragements || !cp.done.mirrorInputs) return { stage: 'copying_reports', done: cp.source.report }
  return { stage: 'copying_memories', done: cp.source.memory + cp.source.state }
}

// ---------------------------------------------------------------- runner

/** Referenced media objects that may be absent from storage without stopping a run. */
const MAX_MISSING_MEDIA = 0

const tally = (keys: string[]): Record<string, number> => {
  const out: Record<string, number> = {}
  for (const key of keys) out[key] = (out[key] ?? 0) + 1
  return out
}

/** Collection names of a document path, with every document ID replaced. */
const collectionOf = (path: string): string => path.split('/').filter((_, i) => i % 2 === 0).join('/*/')

/** The top folder (media references are relative to the account) and the file extension, never the name. */
const mediaShape = (ref: string): string => {
  const ext = /\.([a-z0-9]{1,5})$/i.exec(ref)?.[1]?.toLowerCase() ?? 'none'
  return `${ref.split('/')[0]}.${ext}`
}

/**
 * What blocked a run, as numbers: how many documents per finding, grouped by
 * collection and reason. No document ID, no object key, no content.
 */
export function summarizeFindings(report: MigrationReport): Record<string, unknown> {
  const counts: Record<string, string> = {}
  if (report.vault) {
    for (const key of Object.keys(report.vault) as (keyof typeof report.vault)[]) {
      if (report.source[key] !== report.vault[key]) counts[key] = `${report.source[key]}>${report.vault[key]}`
    }
  }
  return {
    blockers: tally(report.blockers.map((b) => b.code)),
    source: report.source,
    countDiff: counts,
    quarantine: tally(report.quarantine.map((q) => `${collectionOf(q.path)} ${q.reason}`)),
    refusedMedia: tally(report.refusedMedia.map((r) => `${collectionOf(r.path)} ${r.reason}`)),
    pendingRecordings: report.pendingRecordings.length,
    media: { refs: report.media.refs, checked: report.media.checked, missing: tally(report.media.missing.map(mediaShape)) },
  }
}

const idleView = (): RunView => ({ runId: null, state: 'idle', stage: 'starting', done: 0, total: 0, error: null, dryRun: false })

export class MigrationRunner {
  private readonly deps: RunnerDeps
  private active: Job | null = null
  private readonly starting = new Map<string, Promise<RunView>>()
  /** The last finished job of each account, until the process ends. */
  private readonly finished = new Map<string, Job>()

  constructor(deps: RunnerDeps) {
    this.deps = deps
  }

  private reader(): FirestoreReader {
    return createAdminReader(this.deps.firestore, this.deps.sdk)
  }

  /** The catalog, or a refusal: 503 without a database, 403 for an account that may not migrate. */
  check(uid: string): CatalogStore {
    const store = this.deps.getStore()
    if (!store) throw new VaultHttpError(503, 'vault_unavailable')
    if (!uid || (this.deps.allowList && !this.deps.allowList.has(uid))) throw new VaultHttpError(403, 'migration_not_allowed')
    return store
  }

  /**
   * Start a run, continue an interrupted one, or answer with the run that is
   * already working. Takes ownership of `key` and zeroes it. Rejects with a
   * VaultHttpError for every refusal.
   */
  start(uid: string, key: Buffer, dryRun: boolean): Promise<RunView> {
    try {
      const store = this.check(uid)
      if (this.active?.uid === uid) {
        key.fill(0)
        return Promise.resolve({ ...this.active.view })
      }
      const pending = this.starting.get(uid)
      if (pending) {
        key.fill(0)
        return pending
      }
      if (this.active || this.starting.size > 0) throw new VaultHttpError(503, 'migration_busy')
      const begun = this.begin(store, uid, key, dryRun).finally(() => this.starting.delete(uid))
      this.starting.set(uid, begun)
      return begun
    } catch (err) {
      key.fill(0)
      return Promise.reject(err)
    }
  }

  private async begin(store: CatalogStore, uid: string, key: Buffer, dryRun: boolean): Promise<RunView> {
    let dek: CryptoKey
    try {
      dek = await importDek(key)
    } catch {
      throw new VaultHttpError(400, 'invalid_request')
    } finally {
      key.fill(0)
    }

    let latest: Awaited<ReturnType<typeof latestServerRun>>
    try {
      const account = await store.getAccount(uid)
      if (account?.backend === 'vault') throw new VaultHttpError(409, 'already_on_vault')
      latest = await latestServerRun(store, uid)
    } catch (err) {
      const mapped = toHttpError(err)
      if (mapped) throw new VaultHttpError(mapped.status, String(mapped.body.error))
      throw err
    }

    const resumed = !dryRun && latest.run !== null && UNFINISHED.has(latest.run.state)
    if (!dryRun && !resumed && latest.attempts >= MAX_RUNS_PER_ACCOUNT) throw new VaultHttpError(409, 'too_many_runs')
    const runId = dryRun ? randomUUID() : resumed ? latest.run!.runId : serverRunId(uid, latest.attempts + 1)

    const job: Job = {
      uid,
      view: { runId, state: 'running', stage: 'starting', done: 0, total: 0, error: null, dryRun },
      abort: new AbortController(),
      finished: Promise.resolve(),
      reads: 0,
      puts: 0,
      fenced: resumed && latest.run!.state === 'fenced',
      counted: null,
    }
    const reader = this.countingReader(job)

    // Before anything is written: the key must open ciphertext this account already has.
    const catalog = createCatalogApi({
      store, fence: this.deps.fence, allowList: this.deps.allowList ?? new Set([uid]), uid, runId,
      onAction: (action, checkpoint) => this.onAction(job, action, checkpoint),
    })
    const objects = createS3VaultStore({
      client: this.deps.s3, bucket: this.deps.bucket, uid, authorizePut: catalog.authorizePut, readOnly: dryRun,
    })
    let verdict
    try {
      verdict = await verifyDataKey({ uid, dek, reader, store: objects, enrollmentCheck: this.deps.enrollmentCheck })
    } catch (err) {
      // The name only. A message can quote a document path or an object key.
      console.error('[vault-migration] key check could not run:', err instanceof Error ? err.name : 'Error')
      throw new VaultHttpError(503, 'vault_unavailable')
    }
    if (verdict === 'wrong') throw new VaultHttpError(400, 'data_key_rejected')
    if (verdict === 'unverifiable') throw new VaultHttpError(400, 'data_key_unverifiable')

    this.active = job
    job.finished = this.execute(job, dek, reader, catalog, objects)
    return { ...job.view }
  }

  /** Adds up reads. Used for the key check, and wrapped again for stage tracking. */
  private countingReader(job: Job): FirestoreReader {
    const inner = this.reader()
    return {
      async getDoc(path) {
        job.reads += 1
        return inner.getDoc(path)
      },
      async getPage(query) {
        const docs = await inner.getPage(query)
        job.reads += Math.max(1, docs.length)
        return docs
      },
      async count(collection) {
        const n = await inner.count(collection)
        job.reads += Math.max(1, Math.ceil(n / 1000))
        return n
      },
    }
  }

  private enter(job: Job, stage: RunStage, done = 0, total = 0): void {
    job.view.stage = stage
    job.view.done = done
    job.view.total = total
  }

  private onAction(job: Job, action: string, checkpoint?: MigrationCheckpoint | null): void {
    if (action === 'load' || action === 'checkpoint') {
      if (checkpoint) job.counted = { ...checkpoint.source }
      if (checkpoint?.phase === 'copied' && !job.fenced) this.enter(job, 'verifying')
    } else if (action === 'counts') {
      this.enter(job, job.fenced ? 'switching' : 'fencing')
    } else if (action === 'fence') {
      job.fenced = true
      this.enter(job, 'copying_changes')
    }
  }

  /** The reader the migrator gets: counts reads and keeps the stage and its counts current. */
  private trackingReader(job: Job, counted: FirestoreReader): FirestoreReader {
    const uid = job.uid
    const state = job
    const seen: Partial<Record<CopyStage, number>> = {}
    const totals: Partial<Record<CopyStage, number>> = {}
    const base = (stage: CopyStage): number => {
      const c = state.counted
      if (!c) return 0
      if (stage === 'copying_entries') return c.entry
      if (stage === 'copying_conversations') return c.conversation
      if (stage === 'copying_messages') return c.message
      if (stage === 'copying_reports') return c.report
      if (stage === 'copying_memories') return c.memory + c.state
      return 0
    }
    return {
      getDoc: async (path) => {
        if (!state.fenced && path === `users/${uid}`) this.enter(job, 'copying_profile', 0, 1)
        const doc = await counted.getDoc(path)
        if (state.fenced) job.view.done += 1
        else if (job.view.stage === 'copying_profile') job.view.done = 1
        return doc
      },
      getPage: async (query) => {
        const docs = await counted.getPage(query)
        if (state.fenced) {
          if (job.view.stage !== 'copying_changes') this.enter(job, 'copying_changes')
          job.view.done += docs.length
          return docs
        }
        const stage = stageForPath(query.path, uid)
        if (!stage) return docs
        if (seen[stage] === undefined) seen[stage] = base(stage)
        if (totals[stage] === undefined) {
          let total = 0
          for (const collection of totalsFor(stage, uid)) total += await counted.count(collection)
          totals[stage] = total
        }
        seen[stage]! += docs.length
        this.enter(job, stage, seen[stage], Math.max(totals[stage]!, totals[stage]! > 0 ? seen[stage]! : 0))
        return docs
      },
      count: (collection) => counted.count(collection),
    }
  }

  private async execute(
    job: Job,
    dek: CryptoKey,
    counted: FirestoreReader,
    catalog: ReturnType<typeof createCatalogApi>,
    objects: ReturnType<typeof createS3VaultStore>,
  ): Promise<void> {
    const { uid, view } = job
    const tuning = this.deps.tuning ?? {}
    let report: MigrationReport | null = null
    try {
      // Yield once, so the caller has its 202 before the first read of the run.
      await new Promise<void>((resolve) => setImmediate(resolve))
      const store = {
        get: objects.get,
        put: objects.put,
        list: objects.list,
        head: async (key: string) => {
          const found = await objects.head(key)
          if (view.stage === 'verifying') view.done += 1
          return found
        },
      }
      const migrator = createMigrator({
        uid,
        reader: this.trackingReader(job, counted),
        store,
        api: catalog.api,
        dek,
        now: this.deps.now ?? (() => Date.now()),
        runId: view.runId!,
        deviceId: RUNNER_DEVICE_ID,
        checkpoints: catalog.checkpoints,
        signal: job.abort.signal,
        // A late call recording is written to the vault by the client after the
        // switch, and a few entries name audio that was never uploaded: neither
        // stops the run. Both are still counted in the findings line.
        options: { allowPendingRecordings: false, maxMissingMedia: MAX_MISSING_MEDIA, ...tuning },
        onProgress: async (event) => {
          if (event.phase === 'delta' && event.step === 'delta-committed') this.enter(job, 'verifying')
          if (view.dryRun && event.phase === 'copy' && event.collection === 'factState') this.enter(job, 'verifying')
          await this.deps.onProgress?.(event, { ...view })
        },
      })
      report = view.dryRun ? await migrator.dryRun() : await migrator.migrate()
      const codes = report.blockers.map((b) => b.code)
      if (report.outcome === 'switched') {
        view.state = 'done'
        this.enter(job, 'switching')
      } else if (report.outcome === 'dry-run') {
        view.state = codes.length > 0 ? 'failed' : 'done'
        view.error = codes.length > 0 ? plainError(codes, null) : null
      } else if (report.outcome === 'aborted') {
        view.state = 'interrupted'
      } else {
        view.state = 'failed'
        view.error = plainError(codes, [report.error, ...report.steps].filter(Boolean).join('; '))
      }
      // Counts and codes only: no document ID, no path, no key.
      console.log(
        `[vault-migration] run ${view.dryRun ? '(dry) ' : ''}ended: ${report.outcome}` +
        `${codes.length > 0 ? ` [${[...new Set(codes)].join(',')}]` : ''} reads=${job.reads} puts=${objects.puts}`,
      )
      console.log(`[vault-migration] findings: ${JSON.stringify(summarizeFindings(report))}`)
    } catch (err) {
      view.state = 'failed'
      if (err instanceof MigrationNotAllowed) view.error = plainError([], 'migration_not_allowed')
      else if (err instanceof MigrationRunFinished) view.error = plainError([], 'migration_state')
      else if (err instanceof MigrationApiError) view.error = plainError([], err.code)
      else if (err instanceof StorageError) view.error = plainError([], 'StorageError')
      else view.error = plainError([], null)
      // The name only. A message can quote a document path.
      console.error('[vault-migration] run failed:', err instanceof Error ? err.name : 'Error')
    } finally {
      job.puts = objects.puts
      if (this.active === job) this.active = null
      this.finished.set(uid, job)
      forgetAccountBackend(uid)
    }
  }

  /** The state of the account's run, for GET. Rejects with a VaultHttpError for a refusal. */
  async status(uid: string): Promise<RunView> {
    const store = this.check(uid)
    if (this.active?.uid === uid) return { ...this.active.view }
    const last = this.finished.get(uid)
    let account, latest
    try {
      account = await store.getAccount(uid)
      latest = await latestServerRun(store, uid)
    } catch (err) {
      const mapped = toHttpError(err)
      if (mapped) throw new VaultHttpError(mapped.status, String(mapped.body.error))
      throw err
    }
    const run = latest.run
    // A run the catalog still holds open comes first: it is the one to continue.
    if (run && UNFINISHED.has(run.state)) {
      return { ...idleView(), runId: run.runId, state: 'interrupted', ...stageOfRun(run) }
    }
    // Then what this process saw end, while the catalog has nothing newer to say.
    if (last && (last.view.dryRun || !run || run.runId === last.view.runId) && last.view.state !== 'interrupted') {
      return { ...last.view }
    }
    if (!run) {
      if (account?.backend === 'vault') return { ...idleView(), state: 'done', stage: 'switching' }
      return idleView()
    }
    const view: RunView = { ...idleView(), runId: run.runId }
    if (run.state === 'switched') return { ...view, state: 'done', stage: 'switching' }
    return { ...view, state: 'failed', error: plainError([], run.error) }
  }

  /**
   * Stop the working run at its next step without failing it, as a restart of
   * the API would. The run reads as interrupted and continues on the next start.
   */
  stop(): void {
    this.active?.abort.abort()
  }

  /** Resolves when no run is working. */
  async settled(): Promise<void> {
    while (this.starting.size > 0 || this.active) {
      await Promise.allSettled([...this.starting.values()])
      if (this.active) await this.active.finished
    }
  }

  /** Reads and writes of the account's last ended run in this process (measurement and tests). */
  usage(uid: string): { reads: number; puts: number } | null {
    const job = this.active?.uid === uid ? this.active : this.finished.get(uid)
    return job ? { reads: job.reads, puts: job.puts } : null
  }
}
