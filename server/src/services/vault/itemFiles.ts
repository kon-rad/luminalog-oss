import { fileLinks } from './fileIndex'
import { createHash } from 'node:crypto'
import { z } from 'zod'
import { HeadObjectCommand, PutObjectCommand, type S3Client } from '@aws-sdk/client-s3'
import { vaultRootForUid } from './objectUrls'

const base64 = z.string().min(1).refine(x => Buffer.from(x,'base64').toString('base64') === x)
const id = z.string().min(1).max(512).regex(/^[^,\x00]+$/)
const number = z.number().int().nonnegative().safe()
const file = z.object({
  base: number.max(999999999998),
  row: z.object({
    itemId: id, itemType: z.enum(['file','entry','conversation','messages','chunkmap','report','memory','profile','preferences','state','collection']),
    parentId: id.nullish(), entryType: z.string().max(40).nullish(),
    createdAtMs: number, updatedAtMs: number, deleted: z.boolean(),
    refs: z.array(z.string().max(1024)).default([]),
    flags: z.object({ links: fileLinks.optional(), localModel: z.boolean().optional(), thumbnailRef: z.string().max(1024).optional() }).strict().default({}),
  }),
  envelope: z.object({ v: z.literal(1), alg: z.literal('A256GCM'),
    iv: base64.refine(x => Buffer.from(x,'base64').length === 12),
    tag: base64.refine(x => Buffer.from(x,'base64').length === 16), ct: base64 }).strict(),
})
export const fileRequest = z.object({
  operationId: z.string().uuid(), storageGeneration: number, vaultId: z.string().uuid(),
  files: z.array(file).min(1).max(500),
  objects: z.array(z.object({
    key: z.string().regex(/^vault\/objects\/[0-9a-f]{2}\/[0-9a-f]{32}$/), data: base64,
  })).max(1).default([]),
})
export type FileWriter = (relative: string, bytes: Buffer) => Promise<void>
export const hash = (input: string | Buffer) => createHash('sha256').update(input).digest('hex')
export function fileVersion(key: string, fallback: number) {
  return key.startsWith('vault/items/') ? Number(key.split('/')[3]) : fallback
}
export function objectWriter(client: S3Client, Bucket: string, uid: string): FileWriter {
  const root = vaultRootForUid(uid)
  return async (relative, Body) => {
    const Key = root + relative
    const options = { abortSignal: AbortSignal.timeout(15000) }
    let match: string | undefined
    try {
      const old = await client.send(new HeadObjectCommand({ Bucket, Key }), options)
      if (old.Metadata?.sha256 === hash(Body)) return
      if (relative.startsWith('vault/objects/')) throw new Error('Media already exists')
      if (!old.ETag) throw new Error('Missing file ETag')
      match = old.ETag
    } catch (e: any) {
      if (e?.$metadata?.httpStatusCode !== 404) throw e
    }
    await client.send(new PutObjectCommand({ Bucket, Key, Body, Metadata: { sha256: hash(Body) },
      ContentType: 'application/octet-stream', ...(match ? { IfMatch: match } : { IfNoneMatch: '*' }) }), options)
  }
}
