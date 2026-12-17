import { randomUUID } from 'node:crypto'
import {
  AccountNotFoundError,
  assertItemIds,
  assertUid,
  assertUuid,
  buildChangesPage,
  checkCommit,
  checkWritable,
  clampChangesLimit,
  clampTimelineLimit,
  compareItemIds,
  guardRunId,
  normalizeCommit,
  planGeneration,
  planMigration,
  writesThroughFence,
  type AccountState,
  type CatalogItem,
  type CatalogStore,
  type ChangesPage,
  type ChangesQuery,
  type CommitInput,
  type CommitResult,
  type JsonObject,
  type MigrationAction,
  type MigrationCounts,
  type MigrationResult,
  type MigrationRun,
  type RollbackResult,
  type StorageKind,
  type TimelinePage,
  type TimelineQuery,
  type WriteGuard,
} from './catalogStore'

// In-memory CatalogStore for route and service tests. It applies the same pure
// rules as the SQL store (checkCommit, planMigration, buildChangesPage) and must
// pass the same behavioural suite. Each method body runs without awaiting, so a
// call is atomic in the same way a SQL transaction is.

interface UserState {
  account: AccountState
  operations: Map<string, CommitResult>
  items: Map<string, CatalogItem>
  runs: Map<string, MigrationRun>
}

const clone = <T>(value: T): T => structuredClone(value)

export class MemoryCatalogStore implements CatalogStore {
  private readonly users = new Map<string, UserState>()

  private user(uid: string): UserState | undefined {
    assertUid(uid)
    return this.users.get(uid)
  }

  async getAccount(uid: string): Promise<AccountState | null> {
    const u = this.user(uid)
    return u ? clone(u.account) : null
  }

  async assertWritable(uid: string, guard: WriteGuard): Promise<AccountState> {
    const runId = guardRunId(guard)
    const u = this.user(uid)
    return clone(checkWritable(u?.account ?? null, guard, (runId && u?.runs.get(runId)) || null))
  }

  async commitRevision(uid: string, input: CommitInput, publish?: (account: AccountState) => Promise<string>): Promise<CommitResult> {
    const delta = normalizeCommit(input)
    const u = this.user(uid)
    if (!u) throw new AccountNotFoundError()
    const prior = u.operations.get(input.operationId.toLowerCase())
    if (prior) return { ...prior, replayed: true }

    const runId = guardRunId(input)
    const run = (runId && u.runs.get(runId)) || null
    checkCommit(u.account, input, run)
    if (run && writesThroughFence(u.account, run)) {
      // Counts recorded before this commit no longer describe the vault.
      u.runs.set(runId!, { ...run, sourceCounts: null, vaultCounts: null })
    }
    const result: CommitResult = {
      ...(publish ? { pointerEtag: await publish(u.account) } : {}),
      committed: true, revision: input.revision, cursor: input.revision, replayed: false,
    }
    u.operations.set(input.operationId.toLowerCase(), result)
    for (const item of delta) {
      const existing = u.items.get(item.itemId)
      if (!existing || existing.revision < item.revision) u.items.set(item.itemId, item)
    }
    u.account = {
      ...u.account,
      headRevision: input.revision,
      headManifestSha256: input.manifestSha256,
      firstVaultWriteAtMs:
        u.account.firstVaultWriteAtMs ?? (u.account.backend === 'vault' ? Date.now() : null),
    }
    return { ...result }
  }

  async listChanges(uid: string, query: ChangesQuery): Promise<ChangesPage> {
    const limit = clampChangesLimit(query)
    const u = this.user(uid)
    const ordered = [...(u?.items.values() ?? [])]
      .filter((i) => i.revision > query.after)
      .sort((a, b) => a.revision - b.revision || compareItemIds(a.itemId, b.itemId))
    const page = await buildChangesPage(
      ordered.slice(0, limit + 1), limit, query.after, u?.account.headRevision ?? 0,
      async (revision) => ordered.filter((i) => i.revision === revision),
    )
    return clone(page)
  }

  async listTimeline(uid: string, query: TimelineQuery): Promise<TimelinePage> {
    const limit = clampTimelineLimit(query)
    const u = this.user(uid)
    const time = (i: { createdAtMs: number; updatedAtMs: number }) =>
      query.type === 'conversation' && query.activity ? i.updatedAtMs : i.createdAtMs
    const before = query.before
    const ordered = [...(u?.items.values() ?? [])]
      .filter((i) => i.itemType === query.type && !i.deleted)
      .filter((i) => !before || time(i) < before.createdAtMs
        || (time(i) === before.createdAtMs && compareItemIds(i.itemId, before.itemId) < 0))
      .sort((a, b) => time(b) - time(a) || compareItemIds(b.itemId, a.itemId))
    const refs = ordered.slice(0, limit)
    const last = refs[refs.length - 1]
    return clone({
      refs,
      next: ordered.length > limit ? { createdAtMs: time(last), itemId: last.itemId } : null,
      headRevision: u?.account.headRevision ?? 0,
    })
  }

  async getItems(uid: string, itemIds: string[]): Promise<CatalogItem[]> {
    assertItemIds(itemIds)
    const u = this.user(uid)
    const found: CatalogItem[] = []
    for (const id of new Set(itemIds)) {
      const item = u?.items.get(id)
      if (item && !item.deleted) found.push(clone(item))
    }
    return found
  }

  async getMigrationRun(uid: string, runId: string): Promise<MigrationRun | null> {
    assertUuid(runId, 'runId')
    const run = this.user(uid)?.runs.get(runId.toLowerCase())
    return run ? clone(run) : null
  }

  private migrate(uid: string, runId: string, step: MigrationAction): RollbackResult {
    assertUuid(runId, 'runId')
    const key = runId.toLowerCase()
    const u = this.user(uid)
    const next = planMigration(uid, key, u?.account ?? null, u?.runs.get(key) ?? null, step)
    const state: UserState = u ?? {
      account: next.account, operations: new Map(), items: new Map(), runs: new Map(),
    }
    state.account = clone(next.account)
    state.runs.set(key, clone(next.run))
    this.users.set(uid, state)
    return clone(next)
  }

  private migrateResult(uid: string, runId: string, step: MigrationAction): MigrationResult {
    const { account, run } = this.migrate(uid, runId, step)
    return { account, run }
  }

  async startMigration(uid: string, runId: string): Promise<MigrationResult> {
    return this.migrateResult(uid, runId, { action: 'start', newVaultId: randomUUID() })
  }

  async checkpointMigration(uid: string, runId: string, checkpoint: JsonObject): Promise<MigrationResult> {
    return this.migrateResult(uid, runId, { action: 'checkpoint', checkpoint })
  }

  async recordMigrationCounts(uid: string, runId: string, counts: MigrationCounts): Promise<MigrationResult> {
    return this.migrateResult(uid, runId, { action: 'counts', counts })
  }

  async fenceMigration(uid: string, runId: string): Promise<MigrationResult> {
    return this.migrateResult(uid, runId, { action: 'fence' })
  }

  async switchMigration(uid: string, runId: string, options: { storageKind: StorageKind }): Promise<MigrationResult> {
    return this.migrateResult(uid, runId, { action: 'switch', storageKind: options.storageKind })
  }

  async rollbackMigration(uid: string, runId: string): Promise<RollbackResult> {
    return this.migrate(uid, runId, { action: 'rollback' })
  }

  async failMigration(uid: string, runId: string, error: string): Promise<MigrationResult> {
    return this.migrateResult(uid, runId, { action: 'fail', error })
  }

  async setWritesPaused(uid: string, paused: boolean): Promise<AccountState> {
    const u = this.user(uid)
    if (!u) throw new AccountNotFoundError()
    u.account = { ...u.account, writesPaused: paused }
    return clone(u.account)
  }

  async advanceStorageGeneration(
    uid: string,
    input: { expectedGeneration: number; storageKind: StorageKind },
  ): Promise<AccountState> {
    const u = this.user(uid)
    const next = planGeneration(u?.account ?? null, input)
    u!.account = next
    return clone(next)
  }
}
