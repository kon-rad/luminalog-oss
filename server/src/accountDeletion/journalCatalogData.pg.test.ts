import { randomUUID } from 'node:crypto'
import { Client, Pool } from 'pg'
import { afterAll, beforeAll, describe, expect, it } from 'vitest'
import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import { JOURNAL_MIGRATIONS_DIR, runJournalMigrations } from '../db/migrate'
import { SqlCatalogStore } from '../services/vault/catalogStore'
import { commitItems, switchToVault } from '../services/vault/vaultFixture'
import { deleteJournalCatalogData, sqlJournalCatalogRows, verifyJournalCatalogDataAbsent } from './journalCatalogData'

// Runs only when TEST_JOURNAL_DATABASE_URL points at a disposable Postgres database
// whose role is an ordinary one (not a superuser, no BYPASSRLS), like the SQL
// catalog store suite. It proves the deletion statements against the real schema
// and its row level security.

const url = process.env.TEST_JOURNAL_DATABASE_URL

describe.skipIf(!url)('journal catalog account deletion on Postgres', () => {
  let pool: Pool

  beforeAll(async () => {
    const client = new Client({ connectionString: url })
    await client.connect()
    try { await runJournalMigrations(client) } finally { await client.end() }
    pool = new Pool({ connectionString: url })
  })
  afterAll(async () => { await pool?.end() })

  it('can save, browse and delete on the original three-migration schema', async () => {
    // Use one connection and a session-local schema with no public fallback.
    const legacy = new Pool({ connectionString: url, max: 1 })
    try {
      await legacy.query('CREATE TEMP TABLE session_marker (id int)')
      await legacy.query('SET search_path TO pg_temp')
      for (const name of ['0001_accounts.sql', '0002_catalog.sql', '0003_migration_and_security.sql']) {
        await legacy.query(readFileSync(join(JOURNAL_MIGRATIONS_DIR, name), 'utf8'))
      }
      const store = new SqlCatalogStore(legacy)
      const uid = randomUUID()
      await switchToVault(store, uid)
      await commitItems(store, uid, [{ itemId: 'one', itemType: 'entry' }])
      expect(await store.findFiles(uid, {})).toMatchObject([{ itemId: 'one' }])
      await deleteJournalCatalogData(sqlJournalCatalogRows(legacy), uid)
      expect(await store.getAccount(uid)).toBeNull()
    } finally {
      await legacy.end()
    }
  })

  it('removes one user from every table and leaves another user intact', async () => {
    const store = new SqlCatalogStore(pool)
    const rows = sqlJournalCatalogRows(pool)
    const alice = `user-${randomUUID()}`
    const bob = `user-${randomUUID()}`
    for (const uid of [alice, bob]) {
      await switchToVault(store, uid)
      await commitItems(store, uid, [{ itemId: 'chat-1' }, { itemId: 'entry-1', itemType: 'entry' }])
    }
    // account 1 + migration run 1 + revision 1 + items 2
    expect(await rows.count(alice)).toBe(5)

    await deleteJournalCatalogData(rows, alice)

    expect(await verifyJournalCatalogDataAbsent(rows, alice)).toBe(true)
    expect(await store.getAccount(alice)).toBeNull()
    expect(await rows.count(bob)).toBe(5)
    expect((await store.getAccount(bob))?.backend).toBe('vault')
    // Running it again is a no-op.
    await deleteJournalCatalogData(rows, alice)
  })

  it('counts zero for a user the catalog has never seen', async () => {
    expect(await sqlJournalCatalogRows(pool).count(`user-${randomUUID()}`)).toBe(0)
  })
})
