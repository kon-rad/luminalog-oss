import { Pool } from 'pg'
import { config } from '../config'

// Postgres pool for the portable journal vault catalog.
//
// JOURNAL_DATABASE_URL is optional. With it absent journalPool() returns null and
// nothing connects, so the vault routes can answer "unavailable" and clients
// can retry without switching stores. The pool is created lazily on first use and never at import time.
// Creating a Pool opens no socket: the first query does. A refused or dropped
// connection rejects that query; it never stops the process.

let pool: Pool | null = null
let poolUrl: string | undefined

/** Builds a pool for a connection string. Exported for tests and the migration script. */
export function createJournalPool(connectionString: string): Pool {
  const created = new Pool({
    connectionString,
    max: 10,
    idleTimeoutMillis: 30_000,
    connectionTimeoutMillis: 5_000,
  })
  // An idle client that loses its connection emits 'error' on the pool. Without a
  // listener Node treats that as an uncaught exception and exits.
  created.on('error', (err) => {
    console.error('[journalDb] idle client error:', err.message)
  })
  return created
}

/**
 * The shared catalog pool, or null when no database is configured.
 * `url` defaults to the JOURNAL_DATABASE_URL value from config.
 */
export function journalPool(url: string | undefined = configuredUrl()): Pool | null {
  if (!url) return null
  if (pool && poolUrl === url) return pool
  pool = createJournalPool(url)
  poolUrl = url
  return pool
}

/** Closes the shared pool (graceful shutdown and tests). Safe to call when none exists. */
export async function closeJournalPool(): Promise<void> {
  const current = pool
  pool = null
  poolUrl = undefined
  if (current) await current.end().catch(() => undefined)
}

function configuredUrl(): string | undefined {
  return config.JOURNAL_DATABASE_URL || undefined
}
