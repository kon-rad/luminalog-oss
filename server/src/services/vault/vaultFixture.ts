import { randomUUID } from 'node:crypto'
import type { CatalogStore, DeltaItem, JsonObject } from './catalogStore'
import { MemoryCatalogStore } from './catalogStore.memory'

// Test fixture: accounts on the vault in a MemoryCatalogStore, reached through the
// same migration and commit calls a real client makes. Used by the tests of the
// server code that must behave differently for a vault account.

/** Takes a user through start, fence, counts and switch: backend 'vault', generation 1. */
export async function switchToVault(store: CatalogStore, uid: string): Promise<void> {
  const runId = randomUUID()
  await store.startMigration(uid, runId)
  await store.fenceMigration(uid, runId)
  await store.recordMigrationCounts(uid, runId, { source: { entry: 0 }, vault: { entry: 0 } })
  await store.switchMigration(uid, runId, { storageKind: 'argo_s3' })
}

export interface FixtureItem {
  itemId: string
  itemType?: string
  flags?: JsonObject
  deleted?: boolean
  createdAtMs?: number
}

/** Commits the next revision with the given items for a user already on the vault. */
export async function commitItems(store: CatalogStore, uid: string, items: FixtureItem[]): Promise<void> {
  const account = await store.getAccount(uid)
  if (!account) throw new Error('fixture: no account')
  const revision = account.headRevision + 1
  const delta: DeltaItem[] = items.map(i => ({
    itemId: i.itemId,
    itemType: i.itemType ?? 'conversation',
    entryType: null,
    createdAtMs: i.createdAtMs ?? 1_765_700_000_000,
    updatedAtMs: 1_765_700_000_000,
    deleted: i.deleted ?? false,
    segmentKey: `vault/segments/ab/${i.itemId}`,
    refs: [],
    flags: i.flags ?? {},
  }))
  await store.commitRevision(uid, {
    operationId: randomUUID(),
    storageGeneration: account.storageGeneration,
    expectedPredecessor: account.headRevision,
    revision,
    manifestKey: `vault/manifests/${String(revision).padStart(12, '0')}`,
    manifestSha256: `sha-${revision}`,
    deviceId: 'device-a',
    formatVersion: Math.max(1, account.minFormatVersion),
    delta,
  })
}

/** A memory catalog holding one vault account and its conversations. */
export async function vaultStoreWith(uid: string, items: FixtureItem[] = []): Promise<MemoryCatalogStore> {
  const store = new MemoryCatalogStore()
  await switchToVault(store, uid)
  if (items.length) await commitItems(store, uid, items)
  return store
}

/** A catalog whose every read rejects, as an unreachable database does. Counts the attempts. */
export function unreachableCatalog(): { store: CatalogStore; calls: () => number } {
  let calls = 0
  const fail = async () => { calls++; throw new Error('catalog database is unavailable') }
  // 'then' stays undefined so the store itself is not mistaken for a promise.
  const store = new Proxy({}, { get: (_t, prop) => (prop === 'then' ? undefined : fail) }) as unknown as CatalogStore
  return { store, calls: () => calls }
}

/** Wraps a store and counts its reads, to prove how often the catalog is asked. */
export function countingCatalog(inner: CatalogStore): { store: CatalogStore; getAccount: () => number; getItems: () => number } {
  let accounts = 0
  let items = 0
  const store = new Proxy(inner, {
    get(target, prop, receiver) {
      const value = Reflect.get(target, prop, receiver)
      if (typeof value !== 'function') return value
      return (...args: unknown[]) => {
        if (prop === 'getAccount') accounts++
        if (prop === 'getItems') items++
        return value.apply(target, args)
      }
    },
  })
  return { store, getAccount: () => accounts, getItems: () => items }
}
