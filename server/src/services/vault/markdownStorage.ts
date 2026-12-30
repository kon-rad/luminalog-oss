import { createHash } from 'node:crypto'
import { CopyObjectCommand, HeadObjectCommand, GetObjectCommand, ListObjectsV2Command, PutObjectCommand, type S3Client } from '@aws-sdk/client-s3'
import { z } from 'zod'
import type { SqlCatalogStore } from './catalogStore'
import { classifyVaultKey, vaultRootForUid } from './objectUrls'
import { VaultHttpError } from './sync'

const prefix = 'vault/markdown/v1/'
const documents = prefix + 'documents/'
const assets = prefix + 'assets/'
const limit = 7 * 1024 * 1024
const digest = z.string().regex(/^[a-f0-9]{64}$/)
const revision = z.number().int().positive()
const key = z.string().regex(/^vault\/markdown\/v1\/(documents|assets)\/[a-f0-9]{64}$/)
const binding = z.strictObject({ format: z.literal('argo-md/1'), vaultId: z.uuid(), storageGeneration: revision })
const put = binding.extend({ op: z.literal('put'), key, bytes: z.string(),
  deleted: z.boolean().optional(), assets: z.array(digest).max(128).optional() })
const request = z.union([
  binding.extend({ op: z.literal('list') }),
  binding.extend({ op: z.literal('get'), key }),
  put.extend({ ifNoneMatch: z.literal('*') }),
  put.extend({ ifMatch: z.string().regex(/^"[A-Za-z0-9._+/=-]{1,128}"$/), baseRevision: revision }),
])
const head = z.strictObject({ revision, envelope: z.strictObject({
  v: z.literal(1), alg: z.literal('A256GCM'), iv: z.string(), ct: z.string(), tag: z.string(),
}) })

function invalid(): never { throw new VaultHttpError(400, 'invalid_request') }
function conflict(): never { throw new VaultHttpError(409, 'markdown_conflict') }
function corrupt(): never { throw new VaultHttpError(409, 'reconcile_required') }

function decode(value: string): Buffer {
  const data = Buffer.from(value, 'base64')
  if (!data.length || data.length > limit || data.toString('base64') !== value) invalid()
  return data
}

function readRevision(data: Buffer): number {
  try {
    const wire = head.parse(JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(data)))
    if (decode(wire.envelope.iv).length !== 12 || decode(wire.envelope.tag).length !== 16) invalid()
    decode(wire.envelope.ct)
    return wire.revision
  } catch { return invalid() }
}

function validAsset(data: Buffer, hash: string): boolean {
  if (data.length < 8 || data.toString('hex', 0, 4) !== '4c4c4d31' || !data.readUInt32BE(4) ||
      createHash('sha256').update(data).digest('hex') !== hash) return false
  for (let offset = 8; offset < data.length;) {
    if (offset + 4 > data.length) return false
    const size = data.readUInt32BE(offset)
    offset += 4 + size
    if (size < 28 || offset > data.length) return false
  }
  return true
}

export async function markdownRequest(store: SqlCatalogStore, client: S3Client, bucket: string,
  uid: string, input: unknown) {
  const parsed = request.safeParse(input)
  if (!parsed.success) invalid()
  const body = parsed.data
  const root = vaultRootForUid(uid)
  const location = (relative: string) => ({ Bucket: bucket, Key: root + relative })
  async function read(relative: string) {
    try {
      const result = await client.send(new GetObjectCommand(location(relative)))
      if (!result.Body || !result.ETag || (result.ContentLength ?? Infinity) > limit) {
        if (result.Body && 'destroy' in result.Body) result.Body.destroy()
        corrupt()
      }
      const data = Buffer.from(await result.Body.transformToByteArray())
      if (relative.startsWith(assets) && !validAsset(data, relative.slice(assets.length))) corrupt()
      return { data, etag: result.ETag, deleted: result.Metadata?.deleted === 'true' }
    } catch (error: any) {
      if (error.name === 'NoSuchKey') return null
      throw error
    }
  }

  const generation = body.storageGeneration
  return store.withMarkdown(uid, body.vaultId, generation, body.op === 'put', async db => {
    if (body.op === 'list') {
      const keys = new Set<string>()
      let token: string | undefined
      do {
        const page = await client.send(new ListObjectsV2Command({ Bucket: bucket,
          Prefix: root + documents, ContinuationToken: token }))
        for (const item of page.Contents ?? []) {
          if (!item.Key?.startsWith(root + documents) || !key.safeParse(item.Key.slice(root.length)).success) corrupt()
          keys.add(item.Key.slice(root.length))
        }
        token = page.NextContinuationToken
        if (page.IsTruncated && !token) corrupt()
      } while (token)
      const known = await db.query('SELECT address FROM vault_markdown_heads WHERE uid=$1 AND generation=$2', [uid, generation])
      if (known.rows.some(row => !keys.has(documents + row.address))) corrupt()
      return { keys: [...keys].sort() }
    }

    const document = body.key.startsWith(documents)
    const address = body.key.slice(-64)
    const identity = [uid, generation, address]
    const current = await read(body.key)
    const record = async (version: number, etag: string, deleted: boolean) => {
      await db.query(`UPDATE journal_accounts SET first_vault_write_at=now()
        WHERE uid=$1 AND first_vault_write_at IS NULL`, [uid])
      await db.query(`INSERT INTO vault_markdown_heads(uid,generation,address,revision,etag,deleted)
        VALUES ($1,$2,$3,$4,$5,$6) ON CONFLICT(uid,generation,address) DO UPDATE SET
        revision=excluded.revision, etag=excluded.etag, deleted=excluded.deleted`, [...identity, version, etag, deleted])
    }
    let version = 0
    if (document) {
      const known = (await db.query(`SELECT revision,etag,deleted FROM vault_markdown_heads
        WHERE uid=$1 AND generation=$2 AND address=$3`, identity)).rows[0]
      if (current) {
        try { version = readRevision(current.data) } catch { corrupt() }
      }
      if (known && (!current || version < Number(known.revision) ||
          (version === Number(known.revision) && (current.etag !== known.etag || current.deleted !== known.deleted)) ||
          (known.deleted && version !== Number(known.revision)))) corrupt()
      if (current && (!known || version > Number(known.revision))) await record(version, current.etag, current.deleted)
    }
    if (body.op === 'get') {
      if (!current) throw new VaultHttpError(404, 'not_found')
      return { bytes: current.data.toString('base64'), etag: current.etag }
    }

    const data = decode(body.bytes)
    const base = 'baseRevision' in body ? body.baseRevision : 0
    if (document) {
      if (body.deleted === undefined || !body.assets || (body.deleted && (!base || body.assets.length)) ||
          readRevision(data) !== base + 1) invalid()
      for (const hash of new Set(body.assets)) {
        if (!await read(assets + hash)) throw new VaultHttpError(409, 'missing_asset')
      }
    } else if (base || body.deleted !== undefined || body.assets || !validAsset(data, address)) invalid()
    if (current?.data.equals(data) && current.deleted === !!body.deleted) return { etag: current.etag }
    if (current?.deleted || version !== base || ('ifMatch' in body ? current?.etag !== body.ifMatch : !!current)) conflict()
    try {
      const result = await client.send(new PutObjectCommand({ ...location(body.key), Body: data,
        ContentType: 'application/octet-stream', Metadata: document ? { deleted: String(body.deleted) } : undefined,
        ...('ifMatch' in body ? { IfMatch: body.ifMatch } : { IfNoneMatch: '*' }) }))
      if (!result.ETag) throw new VaultHttpError(503, 'retry_required')
      if (document) await record(base + 1, result.ETag, !!body.deleted)
      return { etag: result.ETag }
    } catch (error: any) {
      if ([409, 412].includes(error.$metadata?.httpStatusCode)) conflict()
      throw error
    }
  })
}

// Preparation never changes the active namespace or the account's format.
// The encrypted index is published last and binds a copy to one source head.
const source = binding.extend({ revision, manifest: digest })
const preparation = z.union([
  source.extend({ op: z.literal('copyMedia'), ref: z.string(), sha: digest.nullable() }),
  source.extend({ op: z.literal('stageDocument'), address: digest, bytes: z.string() }),
  source.extend({ op: z.literal('stageIndex'), bytes: z.string() }),
])

export async function prepareMarkdown(store: Pick<SqlCatalogStore, 'getAccount'>, client: S3Client,
  Bucket: string, uid: string, input: unknown) {
  const parsed = preparation.safeParse(input)
  if (!parsed.success) invalid()
  const body = parsed.data
  const account = await store.getAccount(uid)
  if (!account || account.backend !== 'vault' || account.storageKind !== 'argo_s3' ||
      account.writesPaused || account.documentFormat || account.fileMode || account.vaultId !== body.vaultId ||
      account.storageGeneration !== body.storageGeneration || account.headRevision !== body.revision ||
      account.headManifestSha256 !== body.manifest) conflict()
  const root = vaultRootForUid(uid)
  const stage = root + 'vault/staging/markdown/' + body.storageGeneration + '/' + body.manifest + '/'
  if (body.op === 'copyMedia') {
    const kind = classifyVaultKey(body.ref)
    const legacy = kind === 'legacyVoice' || kind === 'legacyJournalMedia'
    if (!legacy && kind !== 'object') invalid()
    const Key = root + body.ref
    const obj = await client.send(new GetObjectCommand({ Bucket, Key })).catch(err => {
      if (legacy && err.name === 'NoSuchKey') return null
      throw err
    })
    if (!obj) return { missing: true }
    if (!obj.Body || !obj.ETag) corrupt()
    // Count plaintext bytes from LLM1 frame lengths without buffering video or
    // receiving a decryption key. Every frame includes a nonce and GCM tag.
    const hash = createHash('sha256')
    let pending = Buffer.alloc(0), left = 0, start = true, bytes = 0
    for await (const chunk of obj.Body as AsyncIterable<Buffer>) {
      hash.update(chunk)
      let data = pending.length ? Buffer.concat([pending, chunk]) : chunk
      while (data.length) {
        if (left) {
          const n = Math.min(left, data.length)
          left -= n
          data = data.subarray(n)
        } else if (data.length < (start ? 8 : 4)) break
        else if (start) {
          if (data.readUInt32BE() !== 0x4c4c4d31 || !data.readUInt32BE(4)) corrupt()
          start = false
          data = data.subarray(8)
        } else {
          left = data.readUInt32BE()
          if (left < 28) corrupt()
          bytes += left - 28
          data = data.subarray(4)
        }
      }
      pending = Buffer.from(data)
    }
    if (start || left || pending.length) corrupt()
    const sha = hash.digest('hex')
    if (body.sha && sha !== body.sha) corrupt()
    const target = { Bucket, Key: root + 'vault/staging/markdown/assets/' + sha }
    const checksum = Buffer.from(sha, 'hex').toString('base64')
    const check = () => client.send(new HeadObjectCommand({ ...target, ChecksumMode: 'ENABLED' }))
    const prior = await check().catch(err => {
      if (err.name === 'NotFound') return null
      throw err
    })
    if (!prior) await client.send(new CopyObjectCommand({ ...target, CopySource: Bucket + '/' + Key,
      CopySourceIfMatch: obj.ETag, ChecksumAlgorithm: 'SHA256' }))
    if ((prior ?? await check()).ChecksumSHA256 !== checksum) corrupt()
    return { digest: sha, bytes }
  }
  const data = decode(body.bytes)
  if (readRevision(data) !== 1) invalid()
  const sha = createHash('sha256').update(data).digest('hex')
  const Key = stage + (body.op === 'stageIndex' ? 'index' : 'documents/' + body.address + '/' + sha)
  const checksum = Buffer.from(sha, 'hex').toString('base64')
  await client.send(new PutObjectCommand({ Bucket, Key, Body: data, ChecksumSHA256: checksum }))
  const saved = await client.send(new GetObjectCommand({ Bucket, Key }))
  if (!saved.Body || saved.ContentLength !== data.length ||
      !data.equals(Buffer.from(await saved.Body.transformToByteArray()))) corrupt()
  return { digest: sha }
}
