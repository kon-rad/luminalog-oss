import type { S3Client } from '@aws-sdk/client-s3'
import { markdownRequest } from './markdownStorage'
import { importDek, sealField, openField, encodeMarkdown, sha256Hex, utf8 } from './migrationRunner/vendor/argo-vault/src/index.ts'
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

  it('enrolls new empty hosted journals on Markdown and refuses a legacy writer', async () => {
    const uid = 'new-' + randomUUID()
    const id = randomUUID()
    const store = new SqlCatalogStore(pool)
    const counts = {entry:0,conversation:0,message:0,report:0,memory:0,profile:1,state:0,preferences:1}
    await store.startMigration(uid,id)
    await store.fenceMigration(uid,id)
    await store.recordMigrationCounts(uid,id,{source:counts,vault:counts})
    await store.switchMigration(uid,id,{storageKind:'argo_s3'})
    const a = await store.getAccount(uid)
    expect(a).toMatchObject({documentFormat:'argo-md/1',minFormatVersion:3,storageGeneration:1})
    await expect(store.assertWritable(uid,{formatVersion:1,storageGeneration:1})).rejects.toThrow()
    expect(await store.withMarkdown(uid,a!.vaultId!,1,false,async ()=>'opened')).toEqual('opened')
    await store.rollbackMigration(uid,id)
    expect((await store.getAccount(uid))?.documentFormat).toBeUndefined()
  })

  it('writes and reopens an encrypted first Markdown entry and prevents rollback after writing', async () => {
    const uid = 'native-' + randomUUID()
    const id = randomUUID()
    const store = new SqlCatalogStore(pool)
    const counts = {entry:0,conversation:0,message:0,report:0,memory:0,profile:0,state:0,preferences:0}
    await store.startMigration(uid,id)
    await store.fenceMigration(uid,id)
    await store.recordMigrationCounts(uid,id,{source:counts,vault:counts})
    const {account} = await store.switchMigration(uid,id,{storageKind:'argo_s3'})
    const key = await importDek(Buffer.alloc(32,7))
    const address = await sha256Hex(utf8('entries/test.md'))
    const aad = ['argo-md/1',account.vaultId,address,1].join('|')
    const text = encodeMarkdown({kind:'entry',id:'test',title:'Hello',body:'My first entry',assets:[],createdAtMs:1,updatedAtMs:1})
    const envelope = await sealField(key,text,aad)
    const bytes = Buffer.from(JSON.stringify({revision:1,envelope})).toString('base64')
    const path = 'vault/markdown/v1/documents/'+address
    let data:Buffer | undefined
    const fake = {send:async ({input}:any)=>{
      expect(input.Key).toBe('users/'+uid+'/'+path)
      if(input.Body){
        expect(input.IfNoneMatch).toBe('*')
        data=input.Body
        return {ETag:'"one"'}
      }
      if(!data) throw Object.assign(Error(),{name:'NoSuchKey'})
      return {ETag:'"one"',ContentLength:data.length,Body:{transformToByteArray:async()=>data}}
    }} as unknown as S3Client
    const base={format:account.documentFormat,storageGeneration:account.storageGeneration,vaultId:account.vaultId,key:path}
    await markdownRequest(store,fake,'test',uid,{...base,op:'put',deleted:false,assets:[],ifNoneMatch:'*',bytes})
    const result = await markdownRequest(new SqlCatalogStore(pool),fake,'test',uid,{...base,op:'get'})
    expect(await openField(key,JSON.parse(Buffer.from(result.bytes!,'base64').toString()).envelope,aad)).toEqual(text)
    expect((await store.rollbackMigration(uid,id)).reconcileRequired).toBe(true)
  })

  it('isolates enrollment checks by owner without opening a vault', async () => {
    const store = new SqlCatalogStore(pool)
    const uid = 'fresh-' + randomUUID()
    await store.saveEnrollmentCheck(uid, { ct: 'synthetic' })
    expect(await store.enrollmentCheck(uid)).toEqual({ ct: 'synthetic' })
    expect(await store.enrollmentCheck('other-' + randomUUID())).toBeUndefined()
    expect(await store.getAccount(uid)).toMatchObject({ backend: 'firestore', migrationState: 'none' })
  })

  it('stores each file revision at its catalog key, rejects stale edits and recovers a failed upload', async () => {
    const uid = 'files-' + randomUUID()
    const vaultId = randomUUID()
    const c = await pool.connect()
    try {
      await c.query('BEGIN')
      await c.query("SELECT set_config('app.uid', $1, true)", [uid])
      await c.query(`INSERT INTO journal_accounts(uid,backend,storage_kind,vault_id,storage_generation,file_mode,min_format_version)
        VALUES ($1,'vault','argo_s3',$2,1,false,1)`, [uid, vaultId])
      await c.query('COMMIT')
    } finally { c.release() }
    const store = new SqlCatalogStore(pool)
    const expected = { vaultId, storageGeneration: 1, headRevision: 0, headManifestSha256: null }
    await expect(store.enableItemFiles(uid, { ...expected, headRevision: 1 })).rejects.toThrow()
    await store.enableItemFiles(uid, expected)
    expect(await store.getAccount(uid)).toMatchObject({ fileMode: true, minFormatVersion: 2 })
    const files = new Map<string, Buffer>()
    let offline = false
    const put = async (key: string, data: Buffer) => {
      if (offline) throw new Error('offline')
      files.set(key, data)
    }
    const input = (base: number, id = 'same') => ({
      operationId: randomUUID(), vaultId, storageGeneration: 1,
      files: [{ base, row: { itemId: id, itemType: 'entry', entryType: 'text', createdAtMs: 12,
        updatedAtMs: 15, deleted: false, refs: [], flags: {} },
        envelope: { v: 1, alg: 'A256GCM', iv: Buffer.alloc(12).toString('base64'),
          tag: Buffer.alloc(16).toString('base64'), ct: Buffer.from('sealed-' + base).toString('base64') } }],
    })
    const initial = input(0)
    initial.files[0].row.flags = { links: ['another', 'another'] }
    await store.saveFiles(uid, initial, put)
    const [initialRef] = await store.getItems(uid, ['same'])
    const key = initialRef.segmentKey
    expect(key).toMatch(/^vault\/items\/[0-9a-f]{64}\/1\/[0-9a-f]{64}$/)
    const before = files.get(key)
    expect(before).toBeDefined()
    await store.saveFiles(uid, input(0, 'another'), put)
    expect(await store.findFiles(uid, { linksTo: 'another', entryType: 'text' })).toMatchObject([
      { itemId: 'same', revision: 1, links: ['another'] },
    ])
    expect(await store.findFiles(uid, { linkedFrom: 'same' })).toMatchObject([{ itemId: 'another' }])
    expect(await store.findFiles(uid, { updatedSinceMs: 16 })).toEqual([])
    expect(await store.findFiles('another-owner', { linksTo: 'another' })).toEqual([])
    const edit = input(1)
    offline = true
    await expect(store.saveFiles(uid, edit, put)).rejects.toThrow('offline')
    offline = false
    const [editRef] = await store.getItems(uid, ['same'])
    expect(editRef.segmentKey).toMatch(/^vault\/items\/[0-9a-f]{64}\/2\/[0-9a-f]{64}$/)
    expect(files.has(editRef.segmentKey)).toBe(false)
    await store.flushFiles(uid, [editRef.segmentKey], put, true)
    await store.saveFiles(uid, edit, put)
    await store.saveFiles(uid, initial, put)
    expect(files.size).toBe(3)
    expect(files.get(key)).toEqual(before)
    expect(files.get(editRef.segmentKey)).toEqual(Buffer.from(JSON.stringify(edit.files[0].envelope)))
    expect(await store.getItems(uid, ['same'])).toHaveLength(1)
    await expect(store.saveFiles(uid, input(1), put)).rejects.toMatchObject({code: 'item_conflict'})
    await expect(store.saveFiles(uid, input(0), put)).rejects.toMatchObject({code: 'item_conflict'})
    expect(await store.findFiles(uid, { linksTo: 'another' })).toEqual([])
    const writes = await Promise.allSettled([store.saveFiles(uid, input(2), put), store.saveFiles(uid, input(2), put)])
    expect(writes.filter(w => w.status === 'fulfilled')).toHaveLength(1)
    expect(files.size).toBe(4)
    expect((await store.listTimeline(uid, { type: 'entry', limit: 20 })).refs).toHaveLength(2)
    const deletion = input(3)
    deletion.files[0].row.deleted = true
    await store.saveFiles(uid, deletion, put)
    expect(await store.findFiles(uid, { itemId: 'same' })).toEqual([])
    await expect(store.saveFiles(uid, input(4), put)).rejects.toMatchObject({code: 'item_conflict'})
    expect((await store.listTimeline(uid, { type: 'entry', limit: 20 })).refs).toHaveLength(1)
    await expect(store.saveFiles('another-owner', initial, put)).rejects.toThrow()
  })

  it('applies each migration once', async () => {
    const client = new Client({ connectionString: url })
    await client.connect()
    try {
      expect(await runJournalMigrations(client)).toEqual([])
      const { rows } = await client.query('SELECT name FROM schema_migrations ORDER BY name')
      expect(rows.map((r) => r.name)).toEqual([
        '0001_accounts.sql', '0002_catalog.sql', '0003_migration_and_security.sql', '0004_item_files.sql', '0005_file_links.sql', '0006_enrollment_check.sql', '0007_persona_popularity.sql',
        '0008_personas.sql', '0009_ai_billing.sql', '0010_markdown.sql',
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
