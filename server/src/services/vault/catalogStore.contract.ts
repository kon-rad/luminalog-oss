import { randomUUID } from 'node:crypto'
import { beforeEach, describe, expect, it } from 'vitest'
import {
  AccountNotFoundError,
  CatalogValidationError,
  ClientUpdateRequiredError,
  MigrationCountsError,
  MigrationRunNotFoundError,
  MigrationStateError,
  PredecessorMismatchError,
  StaleGenerationError,
  WritesPausedError,
  compareItemIds,
  type CatalogItem,
  type CatalogStore,
  type CommitInput,
  type DeltaItem,
  type TimelineCursor,
} from './catalogStore'

// One behavioural suite for every CatalogStore. It runs against the memory store
// always and against Postgres when TEST_JOURNAL_DATABASE_URL is set. Each test uses
// fresh random uids, so a shared database needs no cleanup between tests.

const newUid = () => `user-${randomUUID()}`

function item(itemId: string, over: Partial<DeltaItem> = {}): DeltaItem {
  return {
    itemId,
    itemType: 'entry',
    entryType: 'text',
    createdAtMs: 1_765_700_000_000,
    updatedAtMs: 1_765_700_000_000,
    deleted: false,
    segmentKey: `vault/segments/ab/${itemId}`,
    refs: [],
    flags: {},
    ...over,
  }
}

function commitInput(revision: number, delta: DeltaItem[], over: Partial<CommitInput> = {}): CommitInput {
  return {
    operationId: randomUUID(),
    storageGeneration: 1,
    expectedPredecessor: revision - 1,
    revision,
    manifestKey: `vault/manifests/${String(revision).padStart(12, '0')}`,
    manifestSha256: `sha-${revision}`,
    deviceId: 'device-a',
    formatVersion: 1,
    delta,
    ...over,
  }
}

/** Takes a new user through start, fence, counts and switch: backend vault, generation 1. */
async function switchedAccount(store: CatalogStore, uid = newUid()): Promise<{ uid: string; runId: string }> {
  const runId = randomUUID()
  await store.startMigration(uid, runId)
  await store.fenceMigration(uid, runId)
  await store.recordMigrationCounts(uid, runId, { source: { entry: 0 }, vault: { entry: 0 } })
  await store.switchMigration(uid, runId, { storageKind: 'argo_s3' })
  return { uid, runId }
}

export function catalogStoreContract(label: string, makeStore: () => CatalogStore | Promise<CatalogStore>): void {
  describe(`CatalogStore contract: ${label}`, () => {
    let store: CatalogStore
    beforeEach(async () => {
      store = await makeStore()
    })

    it('rolls back failed storage and skips publication on retry of a committed operation', async () => {
      const { uid } = await switchedAccount(store)
      const input = commitInput(1, [item('entry')])
      await expect(store.commitRevision(uid, input, async () => { throw new Error('storage failed') })).rejects.toThrow('storage failed')
      expect((await store.getAccount(uid))?.headRevision).toBe(0)
      expect(await store.getItems(uid, ['entry'])).toHaveLength(0)
      await store.commitRevision(uid, input, async () => '"etag"')
      expect(await store.commitRevision(uid, input, async () => { throw new Error('duplicate') }))
        .toMatchObject({ pointerEtag: '"etag"', replayed: true })
    })

    describe('account state', () => {
      it('has no account, changes or timeline for an unknown user', async () => {
        const uid = newUid()
        expect(await store.getAccount(uid)).toBeNull()
        expect(await store.listChanges(uid, { after: 0 })).toEqual({
          items: [], cursor: 0, headRevision: 0, hasMore: false,
        })
        expect(await store.listTimeline(uid, { type: 'entry' })).toEqual({
          refs: [], next: null, headRevision: 0,
        })
        expect(await store.getItems(uid, ['nope'])).toEqual([])
      })

      it('refuses a commit and a write check for a user with no account', async () => {
        const uid = newUid()
        await expect(store.commitRevision(uid, commitInput(1, []))).rejects.toBeInstanceOf(AccountNotFoundError)
        await expect(store.assertWritable(uid, { storageGeneration: 1, formatVersion: 1 }))
          .rejects.toBeInstanceOf(AccountNotFoundError)
      })

      it('start creates the account on Firestore, copying, with a vault ID', async () => {
        const uid = newUid()
        const runId = randomUUID()
        const { account, run } = await store.startMigration(uid, runId)
        expect(account).toMatchObject({
          uid, backend: 'firestore', migrationState: 'copying', storageGeneration: 0, storageKind: null,
          headRevision: 0, headManifestSha256: null, writesPaused: false, minFormatVersion: 1,
          firstVaultWriteAtMs: null,
        })
        expect(account.vaultId).toMatch(/^[0-9a-f-]{36}$/)
        expect(run).toMatchObject({ runId, state: 'copying', checkpoint: {}, sourceCounts: null, vaultCounts: null })

        const again = await store.startMigration(uid, runId)
        expect(again.account.vaultId).toBe(account.vaultId)
        expect(await store.getAccount(uid)).toEqual(account)
      })
    })

    describe('commit', () => {
      it('commits a revision, advances the head and stores the items', async () => {
        const { uid } = await switchedAccount(store)
        const result = await store.commitRevision(uid, commitInput(1, [
          item('e1', { refs: ['journals/e1/audio.m4a'], flags: { localModel: true }, entryType: 'voice' }),
          item('c1#000001', { itemType: 'messages', parentId: 'c1', entryType: null }),
        ]))
        expect(result).toEqual({ committed: true, revision: 1, cursor: 1, replayed: false })

        const account = await store.getAccount(uid)
        expect(account).toMatchObject({ headRevision: 1, headManifestSha256: 'sha-1' })
        expect(typeof account!.firstVaultWriteAtMs).toBe('number')

        const changes = await store.listChanges(uid, { after: 0 })
        expect(changes.items).toEqual<CatalogItem[]>([
          {
            itemId: 'c1#000001', itemType: 'messages', parentId: 'c1', entryType: null,
            createdAtMs: 1_765_700_000_000, updatedAtMs: 1_765_700_000_000, revision: 1, deleted: false,
            segmentKey: 'vault/segments/ab/c1#000001', refs: [], flags: {},
          },
          {
            itemId: 'e1', itemType: 'entry', parentId: null, entryType: 'voice',
            createdAtMs: 1_765_700_000_000, updatedAtMs: 1_765_700_000_000, revision: 1, deleted: false,
            segmentKey: 'vault/segments/ab/e1', refs: ['journals/e1/audio.m4a'], flags: { localModel: true },
          },
        ])
      })

      it('accepts an empty delta', async () => {
        const { uid } = await switchedAccount(store)
        await store.commitRevision(uid, commitInput(1, []))
        expect(await store.listChanges(uid, { after: 0 })).toEqual({
          items: [], cursor: 1, headRevision: 1, hasMore: false,
        })
      })

      it('replays the original result for the same operationId and changes nothing', async () => {
        const { uid } = await switchedAccount(store)
        const first = commitInput(1, [item('e1')])
        await store.commitRevision(uid, first)
        const replay = await store.commitRevision(uid, first)
        expect(replay).toEqual({ committed: true, revision: 1, cursor: 1, replayed: true })
        expect((await store.getAccount(uid))!.headRevision).toBe(1)

        // Still the original answer once the head has moved on and writes are paused.
        await store.commitRevision(uid, commitInput(2, [item('e1', { updatedAtMs: 1_765_800_000_000 })]))
        await store.setWritesPaused(uid, true)
        const late = await store.commitRevision(uid, { ...first, operationId: first.operationId.toUpperCase() })
        expect(late).toEqual({ committed: true, revision: 1, cursor: 1, replayed: true })
        expect((await store.getAccount(uid))!.headRevision).toBe(2)
        const [e1] = await store.getItems(uid, ['e1'])
        expect(e1.revision).toBe(2)
        expect(e1.updatedAtMs).toBe(1_765_800_000_000)
      })

      it('rejects a predecessor mismatch with the current head', async () => {
        const { uid } = await switchedAccount(store)
        await store.commitRevision(uid, commitInput(1, [item('e1')]))
        await store.commitRevision(uid, commitInput(2, [item('e2')]))

        for (const input of [
          commitInput(2, [item('x')]), // behind: expects 1, head is 2
          commitInput(5, [item('x')]), // ahead: expects 4
          commitInput(4, [item('x')], { expectedPredecessor: 2 }), // right predecessor, skipped revision
        ]) {
          const err = await store.commitRevision(uid, input).catch((e) => e)
          expect(err).toBeInstanceOf(PredecessorMismatchError)
          expect(err.code).toBe('predecessor_mismatch')
          expect(err.headRevision).toBe(2)
        }
        expect((await store.getAccount(uid))!.headRevision).toBe(2)
        expect(await store.getItems(uid, ['x'])).toEqual([])
      })

      it('never lets a stale delta move an item or the cursor backwards', async () => {
        const { uid } = await switchedAccount(store)
        await store.commitRevision(uid, commitInput(1, [item('e1', { segmentKey: 'vault/segments/old' })]))
        await store.commitRevision(uid, commitInput(2, [item('e1', { segmentKey: 'vault/segments/new' })]))

        const stale = commitInput(1, [item('e1', { segmentKey: 'vault/segments/stale' })])
        await expect(store.commitRevision(uid, stale)).rejects.toBeInstanceOf(PredecessorMismatchError)

        const account = await store.getAccount(uid)
        expect(account).toMatchObject({ headRevision: 2, headManifestSha256: 'sha-2' })
        const [e1] = await store.getItems(uid, ['e1'])
        expect(e1).toMatchObject({ revision: 2, segmentKey: 'vault/segments/new' })
        const changes = await store.listChanges(uid, { after: 5 })
        expect(changes.cursor).toBe(5)
        expect(changes.headRevision).toBe(2)
      })

      it('lets exactly one of several concurrent commits on the same predecessor win', async () => {
        const { uid } = await switchedAccount(store)
        const settled = await Promise.allSettled(
          Array.from({ length: 6 }, (_, i) => store.commitRevision(uid, commitInput(1, [item(`race-${i}`)]))),
        )
        const won = settled.filter((s) => s.status === 'fulfilled')
        const lost = settled.filter((s) => s.status === 'rejected') as PromiseRejectedResult[]
        expect(won).toHaveLength(1)
        expect(lost).toHaveLength(5)
        for (const l of lost) expect(l.reason).toBeInstanceOf(PredecessorMismatchError)
        expect((await store.getAccount(uid))!.headRevision).toBe(1)
        expect((await store.listChanges(uid, { after: 0 })).items).toHaveLength(1)
      })

      it('rejects a writer on a stale storage generation', async () => {
        const { uid } = await switchedAccount(store)
        const err = await store.commitRevision(uid, commitInput(1, [item('e1')], { storageGeneration: 0 }))
          .catch((e) => e)
        expect(err).toBeInstanceOf(StaleGenerationError)
        expect(err.code).toBe('stale_generation')
        expect(err.storageGeneration).toBe(1)
        expect((await store.getAccount(uid))!.headRevision).toBe(0)
      })

      it('rejects commits while writes are paused and accepts them again after', async () => {
        const { uid } = await switchedAccount(store)
        expect((await store.setWritesPaused(uid, true)).writesPaused).toBe(true)
        const input = commitInput(1, [item('e1')])
        const err = await store.commitRevision(uid, input).catch((e) => e)
        expect(err).toBeInstanceOf(WritesPausedError)
        expect(err.code).toBe('writes_paused')
        await expect(store.assertWritable(uid, { storageGeneration: 1, formatVersion: 1 }))
          .rejects.toBeInstanceOf(WritesPausedError)

        await store.setWritesPaused(uid, false)
        expect(await store.commitRevision(uid, input)).toMatchObject({ revision: 1, replayed: false })
      })

      it('rejects commits while a migration fence is up', async () => {
        const uid = newUid()
        const runId = randomUUID()
        await store.startMigration(uid, runId)
        await store.commitRevision(uid, commitInput(1, [item('copied')], { storageGeneration: 0 }))
        // A write before the switch is the migrator copying, not a user's vault write.
        expect((await store.getAccount(uid))!.firstVaultWriteAtMs).toBeNull()

        const fenced = await store.fenceMigration(uid, runId)
        expect(fenced.account).toMatchObject({ writesPaused: true, migrationState: 'fenced' })
        await expect(store.commitRevision(uid, commitInput(2, [item('late')], { storageGeneration: 0 })))
          .rejects.toBeInstanceOf(WritesPausedError)
      })

      it('lets only the fenced migration run commit through its fence, and drops its counts', async () => {
        const uid = newUid()
        const runId = randomUUID()
        const otherRun = randomUUID()
        await store.startMigration(uid, runId)
        await store.startMigration(uid, otherRun)
        await store.commitRevision(uid, commitInput(1, [item('copied')], { storageGeneration: 0 }))
        await store.fenceMigration(uid, runId)
        const counts = { source: { entry: 1 }, vault: { entry: 1 } }
        await store.recordMigrationCounts(uid, runId, counts)

        // An ordinary client, an unknown run, a run that is not the fenced one and
        // another user's run ID are all refused.
        const late = (over: Partial<CommitInput>) =>
          commitInput(2, [item('late')], { storageGeneration: 0, ...over })
        for (const migrationRunId of [undefined, randomUUID(), otherRun]) {
          await expect(store.commitRevision(uid, late({ migrationRunId }))).rejects.toBeInstanceOf(WritesPausedError)
          await expect(store.assertWritable(uid, { storageGeneration: 0, formatVersion: 1, migrationRunId }))
            .rejects.toBeInstanceOf(WritesPausedError)
        }
        await expect(store.commitRevision(uid, late({ migrationRunId: 'not-a-uuid' })))
          .rejects.toBeInstanceOf(CatalogValidationError)
        expect((await store.getMigrationRun(uid, runId))!.sourceCounts).toEqual(counts.source)

        // The fenced run passes, still bound by generation and predecessor.
        await expect(store.commitRevision(uid, late({ migrationRunId: runId, storageGeneration: 1 })))
          .rejects.toBeInstanceOf(StaleGenerationError)
        await expect(store.commitRevision(uid, commitInput(3, [item('late')], { storageGeneration: 0, migrationRunId: runId })))
          .rejects.toBeInstanceOf(PredecessorMismatchError)
        expect((await store.assertWritable(uid, { storageGeneration: 0, formatVersion: 1, migrationRunId: runId.toUpperCase() }))
          .migrationState).toBe('fenced')
        const input = late({ migrationRunId: runId })
        expect(await store.commitRevision(uid, input)).toMatchObject({ revision: 2, replayed: false })
        expect(await store.getAccount(uid)).toMatchObject({
          headRevision: 2, writesPaused: true, migrationState: 'fenced', firstVaultWriteAtMs: null,
        })

        // The commit dropped the counts: the switch needs counts taken after it.
        expect(await store.getMigrationRun(uid, runId)).toMatchObject({ state: 'fenced', sourceCounts: null, vaultCounts: null })
        const missing = await store.switchMigration(uid, runId, { storageKind: 'argo_s3' }).catch((e) => e)
        expect(missing).toBeInstanceOf(MigrationCountsError)
        expect(missing.reason).toBe('missing')
        // A replay of the same operation changes nothing, counts included.
        await store.recordMigrationCounts(uid, runId, { source: { entry: 2 }, vault: { entry: 2 } })
        expect(await store.commitRevision(uid, input)).toMatchObject({ revision: 2, replayed: true })
        const done = await store.switchMigration(uid, runId, { storageKind: 'argo_s3' })
        expect(done.account).toMatchObject({ backend: 'vault', storageGeneration: 1, writesPaused: false })

        // After the switch the run ID gives no way through an ordinary pause.
        await store.setWritesPaused(uid, true)
        await expect(store.commitRevision(uid, commitInput(3, [item('x')], { migrationRunId: runId })))
          .rejects.toBeInstanceOf(WritesPausedError)
      })

      it('rejects a client whose format is older than the account minimum', async () => {
        const { uid } = await switchedAccount(store)
        const err = await store.commitRevision(uid, commitInput(1, [item('e1')], { formatVersion: 0 }))
          .catch((e) => e)
        expect(err).toBeInstanceOf(ClientUpdateRequiredError)
        expect(err.code).toBe('client_update_required')
        expect(err.minFormatVersion).toBe(1)
      })

      it('validates the request before touching state', async () => {
        const { uid } = await switchedAccount(store)
        const bad: CommitInput[] = [
          commitInput(1, [item('e1')], { operationId: 'not-a-uuid' }),
          commitInput(1, [item('e1'), item('e1')]),
          commitInput(1, Array.from({ length: 501 }, (_, i) => item(`e${i}`))),
          commitInput(1, [item('e1', { createdAtMs: -1 })]),
          commitInput(1, [item('')]),
          commitInput(1, [item('e1')], { manifestSha256: '' }),
        ]
        for (const input of bad) {
          await expect(store.commitRevision(uid, input)).rejects.toBeInstanceOf(CatalogValidationError)
        }
        expect((await store.getAccount(uid))!.headRevision).toBe(0)
      })

      it('accepts the largest allowed delta of 500 rows', async () => {
        const { uid } = await switchedAccount(store)
        await store.commitRevision(uid, commitInput(1, Array.from({ length: 500 }, (_, i) => item(`e${i}`))))
        const page = await store.listChanges(uid, { after: 0, limit: 10 })
        // One revision larger than the page limit is still delivered whole.
        expect(page.items).toHaveLength(500)
        expect(page).toMatchObject({ cursor: 1, headRevision: 1, hasMore: false })
      })
    })

    describe('changes', () => {
      it('orders by revision then item ID, shows each item once, and includes tombstones', async () => {
        const { uid } = await switchedAccount(store)
        await store.commitRevision(uid, commitInput(1, [item('b'), item('a'), item('c')]))
        await store.commitRevision(uid, commitInput(2, [item('a', { deleted: true }), item('d')]))
        await store.commitRevision(uid, commitInput(3, [item('b', { updatedAtMs: 1_765_900_000_000 })]))

        const all = await store.listChanges(uid, { after: 0 })
        expect(all.items.map((i) => [i.revision, i.itemId, i.deleted])).toEqual([
          [1, 'c', false], [2, 'a', true], [2, 'd', false], [3, 'b', false],
        ])
        expect(all).toMatchObject({ cursor: 3, headRevision: 3, hasMore: false })

        const tail = await store.listChanges(uid, { after: 2 })
        expect(tail.items.map((i) => i.itemId)).toEqual(['b'])
        expect(await store.listChanges(uid, { after: 3 })).toEqual({
          items: [], cursor: 3, headRevision: 3, hasMore: false,
        })
      })

      it('never splits a revision across pages', async () => {
        const { uid } = await switchedAccount(store)
        await store.commitRevision(uid, commitInput(1, [item('a1'), item('a2'), item('a3')]))
        await store.commitRevision(uid, commitInput(2, [item('b1'), item('b2'), item('b3')]))
        await store.commitRevision(uid, commitInput(3, [item('c1')]))

        const p1 = await store.listChanges(uid, { after: 0, limit: 4 })
        expect(p1.items.map((i) => i.itemId)).toEqual(['a1', 'a2', 'a3'])
        expect(p1).toMatchObject({ cursor: 1, headRevision: 3, hasMore: true })

        const p2 = await store.listChanges(uid, { after: p1.cursor, limit: 4 })
        expect(p2.items.map((i) => i.itemId)).toEqual(['b1', 'b2', 'b3', 'c1'])
        expect(p2).toMatchObject({ cursor: 3, hasMore: false })

        // A page limit smaller than the first revision still returns all of it.
        const tiny = await store.listChanges(uid, { after: 0, limit: 1 })
        expect(tiny.items.map((i) => i.itemId)).toEqual(['a1', 'a2', 'a3'])
        expect(tiny).toMatchObject({ cursor: 1, hasMore: true })
      })

      it('rejects a bad cursor or limit', async () => {
        const uid = newUid()
        await expect(store.listChanges(uid, { after: -1 })).rejects.toBeInstanceOf(CatalogValidationError)
        await expect(store.listChanges(uid, { after: 0, limit: 0 })).rejects.toBeInstanceOf(CatalogValidationError)
      })
    })

    describe('timeline', () => {
      it('pages 20 live refs at a time by creation date then ID, with equal timestamps', async () => {
        const { uid } = await switchedAccount(store)
        // 45 entries on only three distinct timestamps, with IDs whose order differs
        // between byte order and a locale collation (case, punctuation, non-ASCII).
        const ids = ['B', 'a', 'Z1', 'a-1', '_x', 'A', 'b', 'é', 'z', '0', 'a_1', 'a.1', 'aB', 'Ab', '~']
        const entries: DeltaItem[] = []
        for (const [t, createdAtMs] of [1_765_700_000_000, 1_765_700_000_001, 1_765_600_000_000].entries()) {
          for (const id of ids) entries.push(item(`${id}/${t}`, { createdAtMs }))
        }
        await store.commitRevision(uid, commitInput(1, [
          ...entries,
          item('conv-1', { itemType: 'conversation', entryType: null, createdAtMs: 1_765_700_000_000 }),
          item('conv-1#000001', { itemType: 'messages', parentId: 'conv-1', createdAtMs: 0 }),
          item('gone', { deleted: true, createdAtMs: 1_765_700_000_000 }),
        ]))

        const expected = [...entries]
          .sort((a, b) => b.createdAtMs - a.createdAtMs || compareItemIds(b.itemId, a.itemId))
          .map((e) => e.itemId)

        const seen: string[] = []
        const sizes: number[] = []
        let before: TimelineCursor | undefined
        for (let page = 0; page < 10; page++) {
          const res = await store.listTimeline(uid, { type: 'entry', before })
          expect(res.headRevision).toBe(1)
          sizes.push(res.refs.length)
          seen.push(...res.refs.map((r) => r.itemId))
          if (!res.next) break
          const last = res.refs[res.refs.length - 1]
          expect(res.next).toEqual({ createdAtMs: last.createdAtMs, itemId: last.itemId })
          before = res.next
        }
        expect(sizes).toEqual([20, 20, 5])
        expect(seen).toEqual(expected)
        expect(new Set(seen).size).toBe(45)

        const conversations = await store.listTimeline(uid, { type: 'conversation' })
        expect(conversations.refs.map((r) => r.itemId)).toEqual(['conv-1'])
        expect(conversations.next).toBeNull()
      })

      it('pages by activity only when requested, including ties', async () => {
        const { uid } = await switchedAccount(store)
        await store.commitRevision(uid, commitInput(1, ['a', 'b', 'c'].map((id, i) =>
          item(id, { itemType: 'conversation', entryType: null, createdAtMs: 10 + i, updatedAtMs: i === 2 ? 20 : 30 }))))
        const query = { type: 'conversation' as const, activity: true, limit: 1 }
        const first = await store.listTimeline(uid, query)
        expect(first.refs[0].itemId).toBe('b')
        expect(first.next).toEqual({ createdAtMs: 30, itemId: 'b' })
        const rest = await store.listTimeline(uid, { ...query, limit: 2, before: first.next! })
        expect(rest.refs.map(r => r.itemId)).toEqual(['a', 'c'])
        expect((await store.listTimeline(uid, { type: 'conversation' })).refs[0].itemId).toBe('c')
      })

      it('caps the page at 20, honours a smaller limit, and ends an exact multiple cleanly', async () => {
        const { uid } = await switchedAccount(store)
        await store.commitRevision(uid, commitInput(1,
          Array.from({ length: 40 }, (_, i) => item(`e${String(i).padStart(2, '0')}`, { createdAtMs: 1000 + (i % 4) }))))

        const big = await store.listTimeline(uid, { type: 'entry', limit: 500 })
        expect(big.refs).toHaveLength(20)
        const second = await store.listTimeline(uid, { type: 'entry', before: big.next! })
        expect(second.refs).toHaveLength(20)
        expect(second.next).toBeNull()

        const small = await store.listTimeline(uid, { type: 'entry', limit: 3 })
        expect(small.refs.map((r) => r.itemId)).toEqual(['e39', 'e35', 'e31'])
        expect(small.next).toEqual({ createdAtMs: 1003, itemId: 'e31' })
      })

      it('drops a deleted item and keeps a re-dated item in its new place', async () => {
        const { uid } = await switchedAccount(store)
        await store.commitRevision(uid, commitInput(1, [
          item('a', { createdAtMs: 3000 }), item('b', { createdAtMs: 2000 }), item('c', { createdAtMs: 1000 }),
        ]))
        await store.commitRevision(uid, commitInput(2, [item('a', { deleted: true, createdAtMs: 3000 })]))
        const res = await store.listTimeline(uid, { type: 'entry' })
        expect(res.refs.map((r) => r.itemId)).toEqual(['b', 'c'])
        expect(res.headRevision).toBe(2)
        expect(res.refs[0]).toMatchObject({ revision: 1, entryType: 'text', segmentKey: 'vault/segments/ab/b' })
      })

      it('rejects an unknown type or a malformed cursor', async () => {
        const uid = newUid()
        await expect(store.listTimeline(uid, { type: 'messages' as never }))
          .rejects.toBeInstanceOf(CatalogValidationError)
        await expect(store.listTimeline(uid, { type: 'entry', before: { createdAtMs: NaN, itemId: 'a' } }))
          .rejects.toBeInstanceOf(CatalogValidationError)
      })
    })

    describe('items and ownership', () => {
      it('returns live items by ID and caps the request at 100', async () => {
        const { uid } = await switchedAccount(store)
        await store.commitRevision(uid, commitInput(1, [item('a'), item('b'), item('gone', { deleted: true })]))
        const found = await store.getItems(uid, ['b', 'gone', 'missing', 'a', 'a'])
        expect(found.map((i) => i.itemId).sort()).toEqual(['a', 'b'])
        expect(await store.getItems(uid, [])).toEqual([])
        await expect(store.getItems(uid, Array.from({ length: 101 }, (_, i) => `i${i}`)))
          .rejects.toBeInstanceOf(CatalogValidationError)
      })

      it('keeps one user out of another user\'s catalog', async () => {
        const alice = (await switchedAccount(store)).uid
        const bob = (await switchedAccount(store)).uid
        await store.commitRevision(alice, commitInput(1, [item('shared-id', { segmentKey: 'vault/segments/alice' })]))

        expect(await store.getItems(bob, ['shared-id'])).toEqual([])
        expect((await store.listChanges(bob, { after: 0 })).items).toEqual([])
        expect((await store.listTimeline(bob, { type: 'entry' })).refs).toEqual([])
        expect((await store.getAccount(bob))!.headRevision).toBe(0)

        // The same item ID and operation ID under another owner are independent.
        const op = commitInput(1, [item('shared-id', { segmentKey: 'vault/segments/bob' })])
        expect((await store.commitRevision(bob, op)).replayed).toBe(false)
        await store.commitRevision(alice, { ...commitInput(2, [item('other')]), operationId: op.operationId })
        expect((await store.getItems(alice, ['shared-id']))[0].segmentKey).toBe('vault/segments/alice')
        expect((await store.getItems(bob, ['shared-id']))[0].segmentKey).toBe('vault/segments/bob')
        expect((await store.getAccount(alice))!.headRevision).toBe(2)
      })

      it('rejects an empty uid', async () => {
        await expect(store.getAccount('')).rejects.toBeInstanceOf(CatalogValidationError)
      })
    })

    describe('migration state', () => {
      it('stores checkpoints and reads the run back', async () => {
        const uid = newUid()
        const runId = randomUUID()
        await expect(store.checkpointMigration(uid, runId, { n: 1 })).rejects.toBeInstanceOf(MigrationRunNotFoundError)
        expect(await store.getMigrationRun(uid, runId)).toBeNull()

        await store.startMigration(uid, runId)
        const { run } = await store.checkpointMigration(uid, runId, { journals: 120, lastId: 'j-120' })
        expect(run.checkpoint).toEqual({ journals: 120, lastId: 'j-120' })
        expect(await store.getMigrationRun(uid, runId)).toEqual(run)
        await expect(store.checkpointMigration(uid, randomUUID(), {})).rejects.toBeInstanceOf(MigrationRunNotFoundError)
        expect(await store.getMigrationRun(newUid(), runId)).toBeNull()
      })

      it('switches only on matching counts recorded after the fence', async () => {
        const uid = newUid()
        const runId = randomUUID()
        await store.startMigration(uid, runId)
        const counts = { source: { entry: 3, conversation: 1 }, vault: { conversation: 1, entry: 3 } }

        const verified = await store.recordMigrationCounts(uid, runId, counts)
        expect(verified.account.migrationState).toBe('verifying')
        expect(verified.run).toMatchObject({ state: 'verifying', sourceCounts: counts.source })
        await expect(store.switchMigration(uid, runId, { storageKind: 'argo_s3' }))
          .rejects.toBeInstanceOf(MigrationStateError)

        // Counts taken before the fence do not count.
        const fenced = await store.fenceMigration(uid, runId)
        expect(fenced.run).toMatchObject({ state: 'fenced', sourceCounts: null, vaultCounts: null })
        const missing = await store.switchMigration(uid, runId, { storageKind: 'argo_s3' }).catch((e) => e)
        expect(missing).toBeInstanceOf(MigrationCountsError)
        expect(missing.reason).toBe('missing')

        await store.recordMigrationCounts(uid, runId, { source: { entry: 3 }, vault: { entry: 2 } })
        const mismatch = await store.switchMigration(uid, runId, { storageKind: 'argo_s3' }).catch((e) => e)
        expect(mismatch).toBeInstanceOf(MigrationCountsError)
        expect(mismatch.reason).toBe('mismatch')
        expect(await store.getAccount(uid)).toMatchObject({ backend: 'firestore', writesPaused: true })

        await store.recordMigrationCounts(uid, runId, counts)
        const switched = await store.switchMigration(uid, runId, { storageKind: 'argo_s3' })
        expect(switched.account).toMatchObject({
          backend: 'vault', migrationState: 'switched', storageGeneration: 1, storageKind: 'argo_s3',
          writesPaused: false,
        })
        expect(switched.run.state).toBe('switched')
        // Repeating the switch is a no-op, and a second run cannot start on a vault account.
        expect((await store.switchMigration(uid, runId, { storageKind: 'argo_s3' })).account.storageGeneration).toBe(1)
        await expect(store.startMigration(uid, randomUUID())).rejects.toBeInstanceOf(MigrationStateError)
      })

      it('rolls back to Firestore before any vault write and fences out the old generation', async () => {
        const { uid, runId } = await switchedAccount(store)
        const rolled = await store.rollbackMigration(uid, runId)
        expect(rolled.reconcileRequired).toBe(false)
        expect(rolled.account).toMatchObject({
          backend: 'firestore', migrationState: 'rolled_back', writesPaused: false, storageGeneration: 2,
        })
        expect(rolled.run.state).toBe('rolled_back')
        await expect(store.commitRevision(uid, commitInput(1, [item('e1')])))
          .rejects.toBeInstanceOf(StaleGenerationError)

        // A later run reuses the same vault ID.
        const retry = await store.startMigration(uid, randomUUID())
        expect(retry.account).toMatchObject({ migrationState: 'copying', vaultId: rolled.account.vaultId })
      })

      it('pauses writes and asks for a reconcile when rolling back after a vault write', async () => {
        const { uid, runId } = await switchedAccount(store)
        await store.commitRevision(uid, commitInput(1, [item('e1')]))
        const rolled = await store.rollbackMigration(uid, runId)
        expect(rolled.reconcileRequired).toBe(true)
        expect(rolled.account).toMatchObject({ backend: 'vault', migrationState: 'switched', writesPaused: true })
        expect(await store.getAccount(uid)).toMatchObject({ backend: 'vault', writesPaused: true })
        await expect(store.commitRevision(uid, commitInput(2, [item('e2')])))
          .rejects.toBeInstanceOf(WritesPausedError)
      })

      it('records a failed run and allows a new one', async () => {
        const uid = newUid()
        const runId = randomUUID()
        await store.startMigration(uid, runId)
        const failed = await store.failMigration(uid, runId, 'copy stopped at journal 12')
        expect(failed.account.migrationState).toBe('failed')
        expect(failed.run).toMatchObject({ state: 'failed', error: 'copy stopped at journal 12' })
        await expect(store.fenceMigration(uid, runId)).rejects.toBeInstanceOf(MigrationStateError)
        expect((await store.startMigration(uid, randomUUID())).account.migrationState).toBe('copying')
      })
    })

    describe('storage generation', () => {
      it('advances only from the expected generation and rejects writers on the old one', async () => {
        const { uid } = await switchedAccount(store)
        await store.commitRevision(uid, commitInput(1, [item('e1')]))

        const stale = await store.advanceStorageGeneration(uid, { expectedGeneration: 0, storageKind: 'user_s3' })
          .catch((e) => e)
        expect(stale).toBeInstanceOf(StaleGenerationError)
        expect(stale.storageGeneration).toBe(1)

        const next = await store.advanceStorageGeneration(uid, { expectedGeneration: 1, storageKind: 'user_s3' })
        expect(next).toMatchObject({ storageGeneration: 2, storageKind: 'user_s3', headRevision: 1 })

        await expect(store.commitRevision(uid, commitInput(2, [item('e2')])))
          .rejects.toBeInstanceOf(StaleGenerationError)
        const ok = await store.commitRevision(uid, commitInput(2, [item('e2')], { storageGeneration: 2 }))
        expect(ok).toMatchObject({ revision: 2, replayed: false })
        await expect(store.advanceStorageGeneration(newUid(), { expectedGeneration: 0, storageKind: 'argo_s3' }))
          .rejects.toBeInstanceOf(AccountNotFoundError)
      })
    })
  })
}
