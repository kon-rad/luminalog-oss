import { createHash } from 'node:crypto'
import { PutObjectCommand, type S3Client } from '@aws-sdk/client-s3'
import { CatalogValidationError, PredecessorMismatchError, type CatalogStore, type CommitInput } from './catalogStore'
import { classifyVaultKey, vaultRootForUid } from './objectUrls'

function invalid(): never { throw new CatalogValidationError('Invalid sealed vault save') }

function bytes(value: unknown): Buffer {
  if (typeof value !== 'string' || !value.length) invalid()
  const data = Buffer.from(value, 'base64')
  if (data.toString('base64') !== value) invalid()
  return data
}

// The client seals the records, manifest and pointer. The API never receives
// the journal key. All keys are relative to the authenticated account.
export async function saveVault(store: CatalogStore, uid: string, input: CommitInput,
  body: Record<string, unknown>, client: S3Client, bucket: string) {
  const root = vaultRootForUid(uid)
  const objects = body.objects
  const prior = body.ifMatch
  if (input.migrationRunId !== undefined || !Array.isArray(objects) || objects.length < 2 || objects.length > 32) invalid()
  if (input.expectedPredecessor === 0 ? prior != null : typeof prior !== 'string' || !/^"[A-Za-z0-9._+/=-]{1,128}"$/.test(prior)) invalid()
  const pointer = bytes(body.pointer)
  let p
  try { p = JSON.parse(pointer.toString('utf8')) } catch { invalid() }
  if (p?.format !== 'argo-vault' || p.formatVersion !== input.formatVersion || p.seal?.alg !== 'A256GCM' ||
      p.storageGeneration !== input.storageGeneration || p.revision !== input.revision ||
      p.manifestKey !== input.manifestKey || p.manifestSha256 !== input.manifestSha256 ||
      input.manifestKey !== 'vault/manifests/' + String(input.revision).padStart(12, '0') + '-' + input.operationId) invalid()
  const parts = new Map<string, Buffer>()
  for (const part of objects) {
    const kind = classifyVaultKey(part?.key)
    if (kind === 'object') {
      const recording = bytes(part.data)
      if (!recording.subarray(0, 4).equals(Buffer.from('LLM1')) || parts.has(part.key) ||
          !input.delta.some(row => row.itemType === 'conversation' && !row.deleted &&
            row.itemId.startsWith('live-') && row.refs?.includes(part.key))) invalid()
      parts.set(part.key, recording)
      continue
    }
    if (kind !== 'segment' && kind !== 'checkpoint' && !(kind === 'manifest' && part.key === input.manifestKey)) invalid()
    if (parts.has(part.key)) invalid()
    parts.set(part.key, bytes(part.data))
  }
  const manifest = parts.get(input.manifestKey)
  if (!manifest || createHash('sha256').update(manifest).digest('hex') !== input.manifestSha256) invalid()
  return store.commitRevision(uid, input, async account => {
    if (account.storageKind !== 'argo_s3' || !account.vaultId || account.vaultId !== p.vaultId ||
        !input.delta.length || input.delta.some(row => !parts.has(row.segmentKey) || classifyVaultKey(row.segmentKey) !== 'segment')) invalid()
    const abortSignal = AbortSignal.timeout(15000)
    async function put(key: string, data: Buffer, match?: string) {
      return client.send(new PutObjectCommand({
        Bucket: bucket, Key: root + key, Body: data, ContentType: 'application/octet-stream',
        ...(match ? { IfMatch: match } : { IfNoneMatch: '*' }),
      }), { abortSignal })
    }
    try {
      // Only the pointer makes the immutable objects visible. A lost SQL
      // acknowledgement is recovered by the existing signed manifest replay.
      for (const [key, data] of parts) await put(key, data)
      const result = await put('vault/current', pointer, typeof prior === 'string' ? prior : undefined)
      if (!result.ETag) throw new Error('Missing pointer ETag')
      return result.ETag
    } catch (err: any) {
      if ([409, 412].includes(err?.$metadata?.httpStatusCode)) throw new PredecessorMismatchError(account.headRevision)
      throw err
    }
  })
}
