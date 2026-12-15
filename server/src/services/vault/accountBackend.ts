import type { Pool } from 'pg'
import type { CatalogItem, CatalogStore, VaultBackend } from './catalogStore'

// Which store holds an account's journal content: Firestore or the vault.
//
// Server code that reads or writes journal content asks here first. The answer
// must cost nothing for an installation without a catalog database:
//   - no database configured: 'firestore', synchronously decided, no I/O at all;
//   - database configured: one catalog (Postgres) read per uid per CACHE_TTL_MS.
// It never reads Firestore.
//
// This module is imported by code on every hosted AI path, so it loads neither the
// configuration nor the Postgres driver until a catalog database is known to be
// configured. The configuration is parsed from the process environment, so an empty
// JOURNAL_DATABASE_URL there means config.JOURNAL_DATABASE_URL is empty too.
//
// A lookup that fails (database unreachable) rejects. Callers that gate hosted
// processing must treat that as "refuse", never as "firestore": an account that
// was switched to the vault must not be judged by a stale Firestore document.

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

/**
 * The account's backend. Resolves 'firestore' without I/O when no catalog is
 * configured, and for a user who has no catalog account. Rejects when the
 * catalog cannot be read.
 */
export function accountBackend(uid: string, now: number = Date.now()): Promise<VaultBackend> {
  if (!vaultCatalogConfigured()) return Promise.resolve('firestore')
  const hit = cache.get(uid)
  if (hit && hit.expiresAt > now) return hit.backend
  if (cache.size >= MAX_CACHED_UIDS) cache.clear()
  const backend = vaultCatalog()
    .then(store => (store ? store.getAccount(uid) : null))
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
