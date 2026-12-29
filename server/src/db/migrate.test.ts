import { mkdtempSync, readdirSync, readFileSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import path from 'node:path'
import { describe, expect, it } from 'vitest'
import { JOURNAL_MIGRATIONS_DIR, runJournalMigrations, type MigrationClient } from './migrate'

// A recording client: enough to check the runner's order of statements without a
// database. The real files are executed by the SQL store suite when
// TEST_JOURNAL_DATABASE_URL is set.
function fakeClient(applied: string[] = [], failOn?: string) {
  const log: string[] = []
  const client: MigrationClient = {
    async query(text, values) {
      log.push(values?.length ? `${text} ${JSON.stringify(values)}` : text)
      if (text === 'SELECT name FROM schema_migrations') return { rows: applied.map((name) => ({ name })) }
      if (failOn && text.includes(failOn)) throw new Error('boom')
      return { rows: [] }
    },
  }
  return { client, log }
}

function tempMigrations(files: Record<string, string>): string {
  const dir = mkdtempSync(path.join(tmpdir(), 'journal-migrations-'))
  for (const [name, sql] of Object.entries(files)) writeFileSync(path.join(dir, name), sql)
  return dir
}

describe('journal migration runner', () => {
  it('ships the numbered migration files', () => {
    expect(readdirSync(JOURNAL_MIGRATIONS_DIR).filter((f) => f.endsWith('.sql')).sort()).toEqual([
      '0001_accounts.sql', '0002_catalog.sql', '0003_migration_and_security.sql', '0004_item_files.sql', '0005_file_links.sql', '0006_enrollment_check.sql', '0007_persona_popularity.sql', '0008_personas.sql', '0009_ai_billing.sql',
      '0010_markdown.sql',
    ])
  })

  it('enables and forces row security with an owner policy on every per-user table', () => {
    const sql = readFileSync(path.join(JOURNAL_MIGRATIONS_DIR, '0003_migration_and_security.sql'), 'utf8')
    for (const table of ['journal_accounts', 'vault_revisions', 'vault_items', 'vault_migration_runs']) {
      expect(sql).toMatch(new RegExp(`ALTER TABLE ${table}\\s+ENABLE ROW LEVEL SECURITY`))
      expect(sql).toMatch(new RegExp(`ALTER TABLE ${table}\\s+FORCE ROW LEVEL SECURITY`))
      expect(sql).toMatch(new RegExp(`ON ${table}\\s+USING \\(uid = current_setting\\('app.uid', true\\)\\)`))
    }
    const personaSql = readFileSync(path.join(JOURNAL_MIGRATIONS_DIR, '0008_personas.sql'), 'utf8')
    for (const table of ['persona_favorites', 'persona_conversation_stats']) {
      expect(personaSql).toMatch(new RegExp(`ALTER TABLE ${table}\\s+ENABLE ROW LEVEL SECURITY`))
      expect(personaSql).toMatch(new RegExp(`ALTER TABLE ${table}\\s+FORCE ROW LEVEL SECURITY`))
      expect(personaSql).toMatch(new RegExp(`ON ${table}\\s+USING \\(uid = current_setting\\('app.uid', true\\)\\)`))
    }
  })

  it('takes the advisory lock, applies files in name order with one transaction each, then unlocks', async () => {
    const dir = tempMigrations({ '0002_b.sql': 'CREATE B', '0001_a.sql': 'CREATE A', 'notes.txt': 'ignored' })
    const { client, log } = fakeClient()
    expect(await runJournalMigrations(client, dir)).toEqual(['0001_a.sql', '0002_b.sql'])
    expect(log[0]).toMatch(/^SELECT pg_advisory_lock\(\$1\)/)
    expect(log[1]).toMatch(/^CREATE TABLE IF NOT EXISTS schema_migrations/)
    expect(log.slice(2)).toEqual([
      'SELECT name FROM schema_migrations',
      'BEGIN', 'CREATE A', 'INSERT INTO schema_migrations (name) VALUES ($1) ["0001_a.sql"]', 'COMMIT',
      'BEGIN', 'CREATE B', 'INSERT INTO schema_migrations (name) VALUES ($1) ["0002_b.sql"]', 'COMMIT',
      expect.stringMatching(/^SELECT pg_advisory_unlock\(\$1\)/),
    ])
  })

  it('skips files already recorded in schema_migrations', async () => {
    const dir = tempMigrations({ '0001_a.sql': 'CREATE A', '0002_b.sql': 'CREATE B' })
    const { client, log } = fakeClient(['0001_a.sql'])
    expect(await runJournalMigrations(client, dir)).toEqual(['0002_b.sql'])
    expect(log).not.toContain('CREATE A')
    expect(await runJournalMigrations(fakeClient(['0001_a.sql', '0002_b.sql']).client, dir)).toEqual([])
  })

  it('rolls back a failing file, stops, and still releases the lock', async () => {
    const dir = tempMigrations({ '0001_a.sql': 'CREATE A', '0002_b.sql': 'CREATE B', '0003_c.sql': 'CREATE C' })
    const { client, log } = fakeClient([], 'CREATE B')
    await expect(runJournalMigrations(client, dir)).rejects.toThrow('journal migration 0002_b.sql failed: boom')
    expect(log).toContain('ROLLBACK')
    expect(log).not.toContain('CREATE C')
    expect(log.filter((l) => l.startsWith('INSERT INTO schema_migrations'))).toHaveLength(1)
    expect(log[log.length - 1]).toMatch(/^SELECT pg_advisory_unlock/)
  })
})
