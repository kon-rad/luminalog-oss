import type { Pool } from 'pg'
import type { CatalogItem, CatalogStore, VaultBackend } from './catalogStore'

// Only a successful catalog lookup can determine migration status.
/** How long one answer is reused. Short, so a switched account is noticed quickly. */
export const ACCOUNT_BACKEND_TTL_MS = 30_000
const MAX_CACHED_UIDS = 10_000

let sqlStore: { pool: Pool; store: CatalogStore } | null = null
let storeOverride: (() => CatalogStore | null) | undefined

interface CacheEntry { expiresAt: number; backend: Promise<VaultBackend> }
const cache = new Map<string, CacheEntry>()

/** True when a catalog database is configured. Decided from memory, no I/O. */
export function vaultCatalogConfigured(): boolean {
  if (storeOverride) return storeOverride() !== null
  return Boolean(process.env.JOURNAL_DATABASE_URL)
}

/** The catalog, or null when no database is configured. Same rule as the vault routes. */
export async function vaultCatalog(): Promise<CatalogStore | null> {
  if (storeOverride) return storeOverride()
  if (!vaultCatalogConfigured()) return null
  const [{ journalPool }, { SqlCatalogStore }] = await Promise.all([
    import('../../db/journalDb.js'),
    import('./catalogStore.js'),
  ])
  const pool = journalPool()
  if (!pool) return null
  if (sqlStore?.pool !== pool) sqlStore = { pool, store: new SqlCatalogStore(pool) }
  return sqlStore.store
}

export function accountBackend(uid: string, now: number = Date.now()): Promise<VaultBackend> {
  if (!vaultCatalogConfigured()) return Promise.reject(new Error('vault catalog is not configured'))
  const hit = cache.get(uid)
  if (hit && hit.expiresAt > now) return hit.backend
  if (cache.size >= MAX_CACHED_UIDS) cache.clear()
  const backend = vaultCatalog()
    .then(store => {
      if (!store) throw new Error('vault catalog is not configured')
      return store.getAccount(uid)
    })
    .then((account): VaultBackend => account?.backend ?? 'firestore')
  const entry: CacheEntry = { expiresAt: now + ACCOUNT_BACKEND_TTL_MS, backend }
  cache.set(uid, entry)
  // A failed lookup is not cached: the next call asks again.
  backend.catch(() => { if (cache.get(uid) === entry) cache.delete(uid) })
  return backend
}

/**
 * The live catalog item of a conversation owned by `uid`, or undefined when the
 * catalog has no such live conversation. Rejects when the catalog cannot be read.
 */
export async function vaultConversation(uid: string, conversationId: string): Promise<CatalogItem | undefined> {
  const store = await vaultCatalog()
  if (!store) throw new Error('vault catalog is not configured')
  if (typeof conversationId !== 'string' || !conversationId || conversationId.includes('/')) return undefined
  const items = await store.getItems(uid, [conversationId])
  return items.find(item => item.itemId === conversationId && item.itemType === 'conversation' && !item.deleted)
}

/**
 * True when the catalog marks the conversation for an on-device model. Mirrors
 * the Firestore rule, where the mere presence of `localModelID` refuses hosted
 * processing: any value other than an explicit false counts as marked.
 */
export function isLocalModelConversation(item: CatalogItem): boolean {
  const flags = item.flags ?? {}
  return Object.prototype.hasOwnProperty.call(flags, 'localModel') && flags.localModel !== false
}

/** Drop the cached answer for one user (account deletion, tests). */
export function forgetAccountBackend(uid: string): void {
  cache.delete(uid)
}

/** Test-only: replace the catalog accessor (undefined restores the default) and clear the cache. */
export function _setVaultCatalogForTests(getStore?: () => CatalogStore | null): void {
  storeOverride = getStore
  cache.clear()
}
