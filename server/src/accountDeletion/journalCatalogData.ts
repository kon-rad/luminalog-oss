import type { Pool, PoolClient } from 'pg'

// Account deletion for the portable journal vault catalog (Postgres).
//
// The catalog holds one account row per user and, under it, the revision log, the
// item index, save receipts and migration runs. Deleting an account removes all of them and
// then checks that none remain. The vault objects themselves live under the
// user's storage prefix (users/<uid>/vault/...), which deletePrivateMedia in
// storageAdapters.ts already purges and verifies as part of users/<uid>/.
//
// A vault kept in the user's own bucket is not reachable from here: the server
// holds no credentials for it, and it stays under the user's control.

/**
 * Every catalog table keyed by uid, children before the account row. A test
 * compares this list with the SQL migrations, so a new per-user table cannot be
 * added without being deleted here.
 */
export const JOURNAL_CATALOG_TABLES = [
  'ai_usage', 'ai_grant', 'ai_hold', 'ai_wallet',
  'persona_favorites',
  'persona_conversation_stats',
  'vault_items',
  'vault_file_receipts',
  'vault_revisions',
  'vault_migration_runs',
  'journal_accounts',
] as const

export interface JournalCatalogRows {
  /** Rows owned by the user across every catalog table. */
  count(uid: string): Promise<number>
  /** Delete the user's rows from every catalog table, in one transaction. */
  delete(uid: string): Promise<void>
}

function validateUID(uid: string) {
  if (!uid || uid.includes('/') || uid === '.' || uid === '..') throw new Error('Invalid account UID')
}

/**
 * Runs `fn` in one transaction with app.uid set, as the catalog store does: the
 * tables enforce row level security on that setting, and every statement also
 * filters on uid itself.
 */
async function withUid<T>(pool: Pool, uid: string, fn: (db: PoolClient, tables: readonly string[]) => Promise<T>): Promise<T> {
  const client = await pool.connect()
  let broken = false
  try {
    await client.query('BEGIN')
    // Optional tables arrive in later migrations (0004 receipts, 0006 personas).
    // Existing vaults must remain deletable before those migrations are installed.
    const { rows } = await client.query(
      `SELECT set_config('app.uid', $1, true),
              to_regclass('vault_file_receipts') IS NOT NULL AS receipts,
              to_regclass('persona_favorites') IS NOT NULL AS persona_favs,
              to_regclass('persona_conversation_stats') IS NOT NULL AS persona_stats`,
      [uid],
    )
    const tables = JOURNAL_CATALOG_TABLES.filter(t => {
      if (t === 'vault_file_receipts') return rows[0].receipts !== false
      if (t === 'persona_favorites') return rows[0].persona_favs !== false
      if (t === 'persona_conversation_stats') return rows[0].persona_stats !== false
      return true
    })
    const result = await fn(client, tables)
    await client.query('COMMIT')
    return result
  } catch (err) {
    await client.query('ROLLBACK').catch(() => { broken = true })
    throw err
  } finally {
    client.release(broken)
  }
}

/** The catalog rows of one user in Postgres. */
export function sqlJournalCatalogRows(pool: Pool): JournalCatalogRows {
  return {
    count: uid => withUid(pool, uid, async (db, tables) => {
      const sum = tables
        .map(table => `(SELECT count(*) FROM ${table} WHERE uid = $1)`)
        .join(' + ')
      const { rows } = await db.query(`SELECT (${sum})::bigint AS remaining`, [uid])
      return Number(rows[0].remaining)
    }),
    delete: uid => withUid(pool, uid, async (db, tables) => {
      for (const table of tables) await db.query(`DELETE FROM ${table} WHERE uid = $1`, [uid])
    }),
  }
}

/**
 * Remove one user's catalog rows and verify none remain. Safe to run again after
 * a failure. With no catalog database (`rows` null) there is nothing to delete
 * and nothing is contacted. A user without catalog rows costs one read and no
 * write. An unreachable database rejects, so the deletion request fails and can
 * be sent again; it never reports completion with rows left behind.
 */
export async function deleteJournalCatalogData(rows: JournalCatalogRows | null, uid: string): Promise<void> {
  validateUID(uid)
  if (!rows) return
  if ((await rows.count(uid)) === 0) return
  await rows.delete(uid)
  if ((await rows.count(uid)) > 0) throw new Error('Journal catalog rows remain')
}

/** True when the catalog holds no row for the user, or there is no catalog. */
export async function verifyJournalCatalogDataAbsent(rows: JournalCatalogRows | null, uid: string): Promise<boolean> {
  validateUID(uid)
  if (!rows) return true
  return (await rows.count(uid)) === 0
}

/**
 * The catalog step of account deletion. `getPool` returns null when no catalog
 * database is configured. `onDeleted` runs after the rows are verified gone (the
 * API uses it to drop its cached account backend for the user).
 */
export function createJournalCatalogDeleter(
  getPool: () => Pool | null,
  onDeleted?: (uid: string) => void,
): (uid: string) => Promise<void> {
  return async uid => {
    const pool = getPool()
    await deleteJournalCatalogData(pool ? sqlJournalCatalogRows(pool) : null, uid)
    onDeleted?.(uid)
  }
}
