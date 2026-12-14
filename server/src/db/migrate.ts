import { readdirSync, readFileSync } from 'node:fs'
import path from 'node:path'
import { Client } from 'pg'

// Migration runner for the journal catalog. Run with `npm run migrate:journal`.
// It is never called at boot. It applies server/migrations/journal/*.sql in name
// order under a Postgres advisory lock, one transaction per file, and records
// each applied file in schema_migrations.

export const JOURNAL_MIGRATIONS_DIR = path.resolve(__dirname, '../../migrations/journal')

// Arbitrary fixed key: two runners started together apply the files once.
const ADVISORY_LOCK_KEY = 4_722_001

export interface MigrationClient {
  query(text: string, values?: unknown[]): Promise<{ rows: any[] }>
}

/** Applies every unapplied migration file. Returns the names applied in this run. */
export async function runJournalMigrations(
  client: MigrationClient,
  dir: string = JOURNAL_MIGRATIONS_DIR,
): Promise<string[]> {
  const files = readdirSync(dir).filter((f) => f.endsWith('.sql')).sort()
  const applied: string[] = []
  await client.query('SELECT pg_advisory_lock($1)', [ADVISORY_LOCK_KEY])
  try {
    await client.query(
      'CREATE TABLE IF NOT EXISTS schema_migrations (name text PRIMARY KEY, applied_at timestamptz NOT NULL DEFAULT now())',
    )
    const done = new Set(
      (await client.query('SELECT name FROM schema_migrations')).rows.map((r) => r.name as string),
    )
    for (const name of files) {
      if (done.has(name)) continue
      const sql = readFileSync(path.join(dir, name), 'utf8')
      await client.query('BEGIN')
      try {
        await client.query(sql)
        await client.query('INSERT INTO schema_migrations (name) VALUES ($1)', [name])
        await client.query('COMMIT')
      } catch (err) {
        await client.query('ROLLBACK')
        throw new Error(`journal migration ${name} failed: ${(err as Error).message}`)
      }
      applied.push(name)
    }
  } finally {
    await client.query('SELECT pg_advisory_unlock($1)', [ADVISORY_LOCK_KEY])
  }
  return applied
}

async function main(): Promise<void> {
  await import('dotenv/config')
  const url = process.env.JOURNAL_DATABASE_URL
  if (!url) {
    console.error('[migrate:journal] JOURNAL_DATABASE_URL is not set. Nothing to do.')
    process.exitCode = 1
    return
  }
  const client = new Client({ connectionString: url })
  await client.connect()
  try {
    const applied = await runJournalMigrations(client)
    console.log(
      applied.length
        ? `[migrate:journal] applied: ${applied.join(', ')}`
        : '[migrate:journal] already up to date',
    )
  } finally {
    await client.end()
  }
}

if (require.main === module) {
  main().catch((err) => {
    console.error('[migrate:journal] failed:', (err as Error).message)
    process.exitCode = 1
  })
}
