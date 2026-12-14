import { randomUUID } from 'node:crypto'
import { Client, Pool } from 'pg'
import { afterAll, beforeAll, describe, expect, it } from 'vitest'
import { runJournalMigrations } from '../../db/migrate'
import { CatalogUnavailableError, SqlCatalogStore } from './catalogStore'
import { catalogStoreContract } from './catalogStore.contract'

// The SQL store runs the shared contract only when TEST_JOURNAL_DATABASE_URL points
// at a disposable Postgres database. The role in that URL must be an ordinary one
// (not a superuser, no BYPASSRLS), or the row security checks below fail loudly.
// Without the variable these suites are skipped.

const url = process.env.TEST_JOURNAL_DATABASE_URL

describe('SqlCatalogStore without a reachable database', () => {
  it('turns a refused connection into CatalogUnavailableError and keeps the process alive', async () => {
    // Port 1 on loopback: nothing listens there, so the connection is refused.
    const pool = new Pool({ connectionString: 'postgres://nobody@127.0.0.1:1/none' })
    const store = new SqlCatalogStore(pool)
    try {
      const err = await store.getAccount('someone').catch((e) => e)
      expect(err).toBeInstanceOf(CatalogUnavailableError)
      expect(err.code).toBe('vault_unavailable')
      await expect(store.listChanges('someone', { after: 0 })).rejects.toBeInstanceOf(CatalogUnavailableError)
    } finally {
      await pool.end()
    }
  })
})

describe.skipIf(!url)('SqlCatalogStore on Postgres', () => {
  let pool: Pool

  beforeAll(async () => {
    const client = new Client({ connectionString: url })
    await client.connect()
    try {
      await runJournalMigrations(client)
    } finally {
      await client.end()
    }
    pool = new Pool({ connectionString: url })
  })

  afterAll(async () => {
    await pool?.end()
  })

  catalogStoreContract('postgres', () => new SqlCatalogStore(pool))

  it('applies each migration once', async () => {
    const client = new Client({ connectionString: url })
    await client.connect()
    try {
      expect(await runJournalMigrations(client)).toEqual([])
      const { rows } = await client.query('SELECT name FROM schema_migrations ORDER BY name')
      expect(rows.map((r) => r.name)).toEqual([
        '0001_accounts.sql', '0002_catalog.sql', '0003_migration_and_security.sql',
      ])
    } finally {
      await client.end()
    }
  })

  describe('row level security', () => {
    const tables = ['journal_accounts', 'vault_revisions', 'vault_items', 'vault_migration_runs']

    async function asUid<T>(uid: string | null, fn: (c: import('pg').PoolClient) => Promise<T>): Promise<T> {
      const c = await pool.connect()
      try {
        await c.query('BEGIN')
        if (uid !== null) await c.query("SELECT set_config('app.uid', $1, true)", [uid])
        return await fn(c)
      } finally {
        await c.query('ROLLBACK')
        c.release()
      }
    }

    async function seed(): Promise<string> {
      const store = new SqlCatalogStore(pool)
      const uid = `rls-${randomUUID()}`
      const runId = randomUUID()
      await store.startMigration(uid, runId)
      await store.commitRevision(uid, {
        operationId: randomUUID(), storageGeneration: 0, expectedPredecessor: 0, revision: 1,
        manifestKey: 'vault/manifests/1', manifestSha256: 'sha', deviceId: 'd', formatVersion: 1,
        delta: [{
          itemId: 'e1', itemType: 'entry', createdAtMs: 1, updatedAtMs: 1, deleted: false,
          segmentKey: 'vault/segments/aa/e1',
        }],
      })
      return uid
    }

    it('runs the tests as a role that row security applies to', async () => {
      const { rows } = await pool.query(
        'SELECT rolsuper, rolbypassrls FROM pg_roles WHERE rolname = current_user',
      )
      expect(rows[0], 'TEST_JOURNAL_DATABASE_URL must use a role without SUPERUSER or BYPASSRLS')
        .toEqual({ rolsuper: false, rolbypassrls: false })
    })

    it('hides every table from another uid and from a session with no uid', async () => {
      const owner = await seed()
      const count = (c: import('pg').PoolClient, t: string) =>
        c.query(`SELECT count(*)::int AS n FROM ${t} WHERE uid = $1`, [owner]).then((r) => r.rows[0].n)

      for (const t of tables) {
        expect(await asUid(owner, (c) => count(c, t)), `${t} as owner`).toBe(1)
        expect(await asUid(`rls-${randomUUID()}`, (c) => count(c, t)), `${t} as another uid`).toBe(0)
        expect(await asUid(null, (c) => count(c, t)), `${t} with no uid`).toBe(0)
      }
    })

    it('refuses to write, change or delete rows under another uid', async () => {
      const owner = await seed()
      const other = `rls-${randomUUID()}`
      await asUid(other, async (c) => {
        await c.query('SAVEPOINT s')
        await expect(c.query('INSERT INTO journal_accounts (uid) VALUES ($1)', [`rls-${randomUUID()}`]))
          .rejects.toMatchObject({ code: '42501' })
        await c.query('ROLLBACK TO SAVEPOINT s')
        await expect(c.query(
          `INSERT INTO vault_items (uid, item_id, item_type, created_at, updated_at, revision, segment_key)
           VALUES ($1, 'planted', 'entry', now(), now(), 9, 'k')`, [owner],
        )).rejects.toMatchObject({ code: '42501' })
        await c.query('ROLLBACK TO SAVEPOINT s')

        const upd = await c.query('UPDATE journal_accounts SET head_revision = 99 WHERE uid = $1', [owner])
        expect(upd.rowCount).toBe(0)
        const del = await c.query('DELETE FROM vault_items WHERE uid = $1', [owner])
        expect(del.rowCount).toBe(0)
        const steal = await c.query('UPDATE vault_items SET segment_key = $1', ['stolen'])
        expect(steal.rowCount).toBe(0)
      })
      const store = new SqlCatalogStore(pool)
      expect(await store.getAccount(owner)).toMatchObject({ headRevision: 1 })
      expect((await store.getItems(owner, ['e1']))[0].segmentKey).toBe('vault/segments/aa/e1')
    })
  })
})
