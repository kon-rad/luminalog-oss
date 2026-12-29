import { createHash, randomUUID } from 'node:crypto'
import type { AddressInfo } from 'node:net'
import express from 'express'
import { Pool } from 'pg'
import { expect, it, vi } from 'vitest'
import { CreateBucketCommand, DeleteObjectCommand, GetObjectCommand, ListObjectsV2Command, PutObjectCommand, S3Client } from '@aws-sdk/client-s3'
import { runJournalMigrations } from '../db/migrate'
import { SqlCatalogStore } from '../services/vault/catalogStore'
import { MarkdownVault } from '../services/vault/migrationRunner/vendor/argo-vault/src/markdown'
import type { ObjectStore } from '../services/vault/migrationRunner/vendor/argo-vault/src/store'
import { createVaultRouter } from './vault'

vi.mock('../config', () => ({ config: { AWS_REGION: 'us-east-1' } }))
vi.mock('../middleware/firebaseAuth', () => ({ db: {}, firebaseAuth(req: any, res: any, next: any) {
  req.uid = req.headers.authorization?.slice(7)
  if (!req.uid) return res.sendStatus(401)
  next()
} }))

const url = process.env.TEST_JOURNAL_DATABASE_URL
const endpoint = process.env.TEST_MARKDOWN_S3_ENDPOINT

it.skipIf(!url || !endpoint)('recovers conditional Markdown heads from isolated S3 with an owner-scoped SQL catalog', async () => {
  expect(new URL(endpoint!).hostname).toBe('127.0.0.1')
  expect(new URL(url!).hostname).toBe('127.0.0.1')
  const pool = new Pool({ connectionString: url })
  const store = new SqlCatalogStore(pool)
  const bucket = 'md-' + randomUUID()
  const client = new S3Client({ endpoint, forcePathStyle: true, region: 'us-east-1',
    credentials: { accessKeyId: 'S3RVER', secretAccessKey: 'S3RVER' } })
  const app = express().use(express.json()).use('/v1/vault', createVaultRouter({ getStore: () => store, s3Client: client, bucket }))
  const server = app.listen(0, '127.0.0.1')
  const owner = randomUUID(), other = randomUUID(), vaultId = randomUUID()
  const binding = { format: 'argo-md/1', storageGeneration: 4, vaultId }
  try {
    await client.send(new CreateBucketCommand({ Bucket: bucket }))
    const db = await pool.connect()
    try {
      await runJournalMigrations(db)
      for (const uid of [owner, other]) {
        await db.query(`SELECT set_config('app.uid',$1,false)`, [uid])
        await db.query(`INSERT INTO journal_accounts(uid,backend,storage_kind,vault_id,storage_generation,markdown_generation,min_format_version)
          VALUES ($1,'vault','argo_s3',$2,4,4,3)`, [uid, vaultId])
      }
      await db.query('RESET app.uid')
    } finally { db.release() }
    async function call(payload: object, uid = owner, path = 'markdown') {
      const response = await fetch(`http://127.0.0.1:${(server.address() as AddressInfo).port}/v1/vault/${path}`, {
        headers: { authorization: 'Bearer ' + uid, 'content-type': 'application/json', 'x-argo-vault-format': '3' },
        method: path === 'account' ? 'GET' : 'POST',
        body: path === 'account' ? undefined : JSON.stringify({ ...binding, ...payload }),
      })
      return { status: response.status, body: await response.json() as any }
    }
    expect((await call({}, owner, 'account')).body.documentFormat).toBe('argo-md/1')
    expect((await call({ op: 'list', storageGeneration: 3 })).status).toBe(409)
    expect((await call({ op: 'list', vaultId: randomUUID() })).status).toBe(426)
    expect((await call({ objects: [{ key: 'vault/current', op: 'put', ifNoneMatch: '*' }] }, owner, 'object-urls')).status).toBe(426)
    await expect(store.assertWritable(owner, { storageGeneration: 4, formatVersion: 99 })).rejects.toMatchObject({ code: 'client_update_required' })

    const secret = await crypto.subtle.generateKey({ name: 'AES-GCM', length: 256 }, true, ['encrypt', 'decrypt'])
    let deleted = false
    let hashes: string[] = []
    let last: Record<string, unknown> = {}
    const transport: ObjectStore = {
      async list() { return (await call({ op: 'list' })).body.keys },
      async get(key) {
        const result = await call({ op: 'get', key })
        if (result.status === 404) return null
        expect(result.status).toBe(200)
        return { bytes: Buffer.from(result.body.bytes, 'base64'), etag: result.body.etag }
      },
      async put(key, bytes, condition) {
        const document = key.includes('/documents/')
        last = { op: 'put', key, bytes: Buffer.from(bytes).toString('base64'), ...condition,
          ...(document ? { deleted, assets: hashes } : {}),
          ...(condition?.ifMatch ? { baseRevision: JSON.parse(Buffer.from(bytes).toString()).revision - 1 } : {}) }
        const result = await call(last)
        if (result.status !== 200) throw new Error(String(result.status))
        return result.body
      },
    }
    const vault = new MarkdownVault(transport, secret, vaultId)
    const asset = await vault.upload('photo.png', 'image/png', Uint8Array.of(1, 2, 3))
    const fields = { title: 'sample', createdAtMs: 1, updatedAtMs: 1, assets: [] }
    const second = await vault.save({ ...fields, kind: 'entry', id: 'B', body: 'unchanged' })
    const secondKey = last.key as string
    const before = await transport.get(secondKey)
    expect((await call({ op: 'get', key: secondKey }, other)).status).toBe(404)
    expect((await call({ op: 'list' }, other)).body.keys).toEqual([])
    expect((await call({ op: 'get', key: '../' + secondKey })).status).toBe(400)
    await vault.save({ ...fields, kind: 'conversation', id: 'chat', messages: [{ id: 'one', author: 'user', atMs: 1, text: 'hello' }] })
    hashes = [asset.digest]
    const entry = { ...fields, kind: 'entry' as const, id: 'A', body: 'first', assets: [asset] }
    const first = await vault.save(entry)
    const firstKey = last.key as string
    const stale = last
    const send = client.send.bind(client)
    const fault = vi.spyOn(client, 'send').mockImplementation(async (command: any) => {
      const response = await send(command)
      if (command instanceof PutObjectCommand) throw new Error('lost acknowledgement')
      return response
    })
    await expect(vault.save({ ...entry, body: 'edited' }, first)).rejects.toThrow('500')
    fault.mockRestore()
    const retry = last
    expect((await call({ ...retry, bytes: stale.bytes })).status).toBe(400)
    const catalogRevision = () => store.withMarkdown(owner, vaultId, 4, false, async connection =>
      Number((await connection.query('SELECT revision FROM vault_markdown_heads WHERE address=$1', [firstKey.slice(-64)])).rows[0].revision))
    expect(await catalogRevision()).toBe(1)
    expect((await call(retry)).status).toBe(200)
    expect(await catalogRevision()).toBe(2)
    const divergent = JSON.parse(Buffer.from(String(retry.bytes), 'base64').toString())
    divergent.envelope.ct = Buffer.from('different candidate').toString('base64')
    expect((await call({ ...retry, bytes: Buffer.from(JSON.stringify(divergent)).toString('base64') })).status).toBe(409)
    expect((await call(stale)).status).toBe(409)
    expect((await call({ ...retry, assets: ['0'.repeat(64)] })).status).toBe(409)
    expect(await transport.get(secondKey)).toEqual(before)
    expect(await vault.get(second)).toEqual(second)
    expect(await transport.list('')).toHaveLength(3)

    const root = `users/${owner}/`
    const recovery = new MarkdownVault({
      async list(prefix) {
        const page = await client.send(new ListObjectsV2Command({ Bucket: bucket, Prefix: root + prefix }))
        return page.Contents!.map(item => item.Key!.slice(root.length))
      },
      async get(key) {
        const result = await client.send(new GetObjectCommand({ Bucket: bucket, Key: root + key }))
        return { bytes: await result.Body!.transformToByteArray(), etag: result.ETag! }
      },
      async put() { throw new Error('read only') },
    }, secret, vaultId)
    const recovered = await recovery.sync()
    expect(recovered.find(item => item.id === 'A')?.document).toEqual({ ...entry, body: 'edited' })
    expect(recovered.find(item => item.id === 'chat')?.document).toMatchObject({ messages: [{ text: 'hello' }] })
    expect(await recovery.download(asset)).toEqual(Uint8Array.of(1, 2, 3))
    hashes = []
    deleted = true
    await vault.remove((await vault.get(first))!)
    expect((await recovery.get(first))?.document).toBeNull()
    expect((await call(stale)).status).toBe(409)
    expect(createHash('sha256').update('entries/A.md').digest('hex')).toBe(firstKey.slice(-64))
    await client.send(new PutObjectCommand({ Bucket: bucket, Key: root + firstKey, Body: Buffer.from(String(stale.bytes), 'base64') }))
    expect((await call({ op: 'get', key: firstKey })).body.error).toBe('reconcile_required')
    await client.send(new DeleteObjectCommand({ Bucket: bucket, Key: root + secondKey }))
    expect((await call({ op: 'list' })).body.error).toBe('reconcile_required')
  } finally {
    server.close()
    client.destroy()
    await pool.end()
  }
}, 30000)
