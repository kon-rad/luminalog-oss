import { readFileSync, readdirSync } from 'node:fs'
import path from 'node:path'
import { describe, expect, it, vi } from 'vitest'
import { DeleteObjectsCommand, ListObjectVersionsCommand, ListObjectsV2Command, type S3Client } from '@aws-sdk/client-s3'
import {
  JOURNAL_CATALOG_TABLES,
  createJournalCatalogDeleter,
  deleteJournalCatalogData,
  sqlJournalCatalogRows,
  verifyJournalCatalogDataAbsent,
  type JournalCatalogRows,
} from './journalCatalogData'
import { createUserDataDeleter } from './deleteUserData'
import { deletePrivateMedia } from './storageAdapters'

/** In-memory stand-in for the catalog tables: table -> uid -> row count. */
function fakeRows(initial: Record<string, Record<string, number>>, opts: { stuck?: boolean } = {}) {
  const tables = structuredClone(initial)
  const calls: string[] = []
  const rows: JournalCatalogRows = {
    count: async uid => {
      calls.push('count')
      return Object.values(tables).reduce((sum, byUid) => sum + (byUid[uid] ?? 0), 0)
    },
    delete: async uid => {
      calls.push('delete')
      if (!opts.stuck) for (const byUid of Object.values(tables)) delete byUid[uid]
    },
  }
  return { rows, tables, calls }
}

const seeded = () => ({
  journal_accounts: { alice: 1, bob: 1 },
  vault_revisions: { alice: 3, bob: 2 },
  vault_items: { alice: 40, bob: 7 },
  vault_file_receipts: { alice: 5, bob: 2 },
  vault_migration_runs: { alice: 1 },
})

describe('journal catalog account deletion', () => {
  it('removes every catalog row of the user, verifies, and leaves other users alone', async () => {
    const { rows, tables, calls } = fakeRows(seeded())
    expect(await verifyJournalCatalogDataAbsent(rows, 'alice')).toBe(false)
    await deleteJournalCatalogData(rows, 'alice')
    expect(await verifyJournalCatalogDataAbsent(rows, 'alice')).toBe(true)
    expect(await verifyJournalCatalogDataAbsent(rows, 'bob')).toBe(false)
    expect(tables.vault_items).toEqual({ bob: 7 })
    expect(tables.vault_file_receipts).toEqual({ bob: 2 })
    expect(calls.slice(1, 4)).toEqual(['count', 'delete', 'count'])
  })

  it('a user with no catalog rows (a Firestore account) costs one read and no write', async () => {
    const { rows, calls } = fakeRows(seeded())
    await deleteJournalCatalogData(rows, 'carol')
    expect(calls).toEqual(['count'])
  })

  it('is safe to run again', async () => {
    const { rows } = fakeRows(seeded())
    await deleteJournalCatalogData(rows, 'alice')
    await expect(deleteJournalCatalogData(rows, 'alice')).resolves.toBeUndefined()
  })

  it('fails when rows remain after the delete', async () => {
    const { rows } = fakeRows(seeded(), { stuck: true })
    await expect(deleteJournalCatalogData(rows, 'alice')).rejects.toThrow('Journal catalog rows remain')
  })

  it('fails when the database is unreachable, so the request can be sent again', async () => {
    const rows: JournalCatalogRows = { count: async () => { throw new Error('connect refused') }, delete: vi.fn() }
    await expect(deleteJournalCatalogData(rows, 'alice')).rejects.toThrow('connect refused')
    expect(rows.delete).not.toHaveBeenCalled()
  })

  it('does nothing and contacts nothing without a catalog database', async () => {
    await expect(deleteJournalCatalogData(null, 'alice')).resolves.toBeUndefined()
    expect(await verifyJournalCatalogDataAbsent(null, 'alice')).toBe(true)
    const getPool = vi.fn(() => null)
    const onDeleted = vi.fn()
    await createJournalCatalogDeleter(getPool, onDeleted)('alice')
    expect(onDeleted).toHaveBeenCalledWith('alice')
  })

  it('rejects an invalid uid', async () => {
    await expect(deleteJournalCatalogData(null, 'a/b')).rejects.toThrow('Invalid account UID')
    await expect(deleteJournalCatalogData(null, '')).rejects.toThrow('Invalid account UID')
  })

  it('lists every per-user table that the SQL migrations create', () => {
    const dir = path.resolve(__dirname, '../../migrations/journal')
    const sql = readdirSync(dir).filter(f => f.endsWith('.sql')).map(f => readFileSync(path.join(dir, f), 'utf8')).join('\n')
    const perUser = sql.split(';')
      .map(statement => statement.match(/CREATE TABLE(?: IF NOT EXISTS)? (\w+)\s*\(([\s\S]*)\)/))
      .filter((m): m is RegExpMatchArray => m !== null && /(^|[\s(,])uid\s+text/.test(m[2]))
      .map(m => m[1])
    expect(perUser.length).toBeGreaterThan(0)
    expect([...JOURNAL_CATALOG_TABLES].sort()).toEqual(perUser.sort())
    // Children first: the account row goes last.
    expect(JOURNAL_CATALOG_TABLES[JOURNAL_CATALOG_TABLES.length - 1]).toBe('journal_accounts')
  })
})

describe('sqlJournalCatalogRows', () => {
  function fakePool(remaining: number, failOn?: string) {
    const queries: Array<{ text: string; values?: unknown[] }> = []
    const release = vi.fn()
    const client = {
      query: vi.fn(async (text: string, values?: unknown[]) => {
        queries.push({ text, values })
        if (failOn && text.includes(failOn)) throw new Error('boom')
        return { rows: [{ remaining: String(remaining), receipts: true }] }
      }),
      release,
    }
    return { pool: { connect: async () => client } as any, queries, release }
  }

  it('counts inside a transaction scoped to the user for row level security', async () => {
    const { pool, queries, release } = fakePool(5)
    expect(await sqlJournalCatalogRows(pool).count('alice')).toBe(5)
    expect(queries[0].text).toBe('BEGIN')
    expect(queries[1]).toEqual({ text: expect.stringContaining("set_config('app.uid', $1, true)"), values: ['alice'] })
    for (const table of JOURNAL_CATALOG_TABLES) expect(queries[2].text).toContain(`FROM ${table} WHERE uid = $1`)
    expect(queries[2].values).toEqual(['alice'])
    expect(queries[3].text).toBe('COMMIT')
    expect(release).toHaveBeenCalledWith(false)
  })

  it('deletes from every table, filtered on uid, in one transaction', async () => {
    const { pool, queries } = fakePool(0)
    await sqlJournalCatalogRows(pool).delete('alice')
    const deletes = queries.filter(q => q.text.startsWith('DELETE'))
    expect(deletes.map(q => q.text)).toEqual(JOURNAL_CATALOG_TABLES.map(t => `DELETE FROM ${t} WHERE uid = $1`))
    expect(deletes.every(q => (q.values as string[])[0] === 'alice')).toBe(true)
    expect(queries[queries.length - 1].text).toBe('COMMIT')
  })

  it('rolls back and rethrows when a statement fails', async () => {
    const { pool, queries, release } = fakePool(0, 'DELETE FROM vault_revisions')
    await expect(sqlJournalCatalogRows(pool).delete('alice')).rejects.toThrow('boom')
    expect(queries[queries.length - 1].text).toBe('ROLLBACK')
    expect(release).toHaveBeenCalled()
  })
})

describe('account deletion order with a journal catalog', () => {
  it('removes the catalog first, then the Firestore data that exists, then the storage prefix', async () => {
    const order: string[] = []
    // An empty Firestore: every query, however it is chained, returns no documents.
    const empty = { empty: true, size: 0, docs: [] as any[], exists: false, data: (): undefined => undefined, get: (): undefined => undefined }
    const query: any = { get: async () => empty, listDocuments: async (): Promise<any[]> => [], listCollections: async (): Promise<any[]> => [] }
    for (const chain of ['where', 'limit', 'orderBy', 'startAfter', 'select']) query[chain] = () => query
    const ref = (path: string): any => ({ ...query, path, collection: (name: string) => coll(`${path}/${name}`) })
    const coll = (path: string): any => ({ ...query, doc: (id: string) => ref(`${path}/${id}`) })
    const db: any = {
      collection: coll,
      collectionGroup: () => query,
      recursiveDelete: async (target: any) => { order.push(`firestore:${target.path}`) },
      runTransaction: async (fn: any) => fn({ get: async () => empty, update: vi.fn(), set: vi.fn(), delete: vi.fn() }),
    }
    const s3 = { send: vi.fn(async (cmd: any) => { order.push(`s3:${cmd.constructor.name}`); return {} }) } as unknown as S3Client
    const deleter = createUserDataDeleter({
      db, s3, bucket: 'bucket', personaSuffix: '_dev',
      vectorCollections: async () => [],
      deleteJournalCatalog: async uid => { order.push(`catalog:${uid}`) },
    })
    await deleter('alice')
    expect(order[0]).toBe('catalog:alice')
    expect(order).toContain('firestore:users/alice')
    expect(order).toContain('firestore:dailyReports/alice')
    expect(order.findIndex(o => o.startsWith('s3:'))).toBeGreaterThan(order.indexOf('firestore:users/alice'))
  })

  it('stops before touching storage when the catalog step fails', async () => {
    const s3 = { send: vi.fn() } as unknown as S3Client
    const deleter = createUserDataDeleter({
      db: {} as any, s3, bucket: 'bucket', personaSuffix: '_dev',
      vectorCollections: async () => [],
      deleteJournalCatalog: async () => { throw new Error('Journal catalog rows remain') },
    })
    await expect(deleter('alice')).rejects.toThrow('Journal catalog rows remain')
    expect(s3.send).not.toHaveBeenCalled()
  })
})

describe('vault objects in the account storage purge', () => {
  it('deletes vault objects under users/<uid>/ and verifies the prefix is empty', async () => {
    const keys = [
      'users/alice/vault/vault.json',
      'users/alice/vault/current',
      'users/alice/vault/manifests/000000000001-op',
      'users/alice/vault/segments/ab/0123',
      'users/alice/vault/objects/cd/4567',
      'users/alice/voice-staging/call_1.json',
    ]
    const bucket = new Set([...keys, 'users/bob/vault/vault.json'])
    const s3 = { send: vi.fn(async (cmd: any) => {
      const prefix: string = cmd.input.Prefix ?? ''
      const live = [...bucket].filter(k => k.startsWith(prefix))
      if (cmd instanceof ListObjectVersionsCommand) return { Versions: live.map(Key => ({ Key, VersionId: 'v1' })) }
      if (cmd instanceof DeleteObjectsCommand) { for (const o of cmd.input.Delete!.Objects!) bucket.delete(o.Key!); return {} }
      if (cmd instanceof ListObjectsV2Command) return { KeyCount: live.length }
      return {}
    }) } as unknown as S3Client
    await deletePrivateMedia(s3, 'bucket', 'alice')
    expect([...bucket]).toEqual(['users/bob/vault/vault.json'])
  })
})
