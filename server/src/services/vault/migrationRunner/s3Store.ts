// TEMPORARY (vault migration runner). Delete with the rest of this folder.
//
// The migrator's object store, over the API's own S3 client instead of signed
// URLs. The rules are the ones of the object URL route: every key is planned by
// `planVaultObject`, so the root is always `users/<uid>/`, only keys of the
// vault layout are accepted, an immutable object is only created
// (If-None-Match: *) and the header and the pointer are only replaced against
// the entity tag that was read (If-Match).
//
// Existing media stays in place and is never fetched or written here: `get` and
// `put` refuse a legacy media key, and `head` asks for the size only.

import {
  GetObjectCommand,
  HeadObjectCommand,
  ListObjectsV2Command,
  PutObjectCommand,
  type S3Client,
} from '@aws-sdk/client-s3'
import { planVaultObject, vaultRootForUid } from '../objectUrls'
import {
  HEADER_KEY,
  POINTER_KEY,
  PreconditionFailedError,
  type MigrationObjectStore,
  type PutCondition,
} from './pkg.ts'

/** Vault objects are small (a segment holds at most 1 MiB of plaintext). Anything larger is refused. */
export const MAX_VAULT_OBJECT_BYTES = 8 * 1024 * 1024
/**
 * A vault checkpoint holds every record of the account, so it grows with the
 * journal. The reader has to load it whole. This bound keeps one object from
 * taking the memory of the API process: a larger account fails its
 * verification before the fence and stays on Firestore.
 */
export const MAX_VAULT_CHECKPOINT_BYTES = 64 * 1024 * 1024

export class StorageError extends Error {
  readonly op: string
  readonly status: number
  constructor(op: string, status: number) {
    // No key and no cause: a key names the account, and an SDK error can quote a request.
    super(`storage ${op} failed with status ${status}`)
    this.name = 'StorageError'
    this.op = op
    this.status = status
  }
}

export interface S3StoreOptions {
  client: S3Client
  bucket: string
  uid: string
  /** Runs before every put: the catalog's writable check, as the object URL route makes it. */
  authorizePut: (key: string) => Promise<void>
  /** True for a dry run: every put throws. */
  readOnly?: boolean
}

export interface S3VaultStore extends MigrationObjectStore {
  /** Number of objects written. */
  puts: number
  /** Number of HEAD requests sent. */
  heads: number
}

function statusOf(err: unknown): number {
  const status = (err as { $metadata?: { httpStatusCode?: unknown } })?.$metadata?.httpStatusCode
  return typeof status === 'number' ? status : 0
}

function isMissing(err: unknown): boolean {
  const name = (err as { name?: unknown })?.name
  return statusOf(err) === 404 || name === 'NoSuchKey' || name === 'NotFound'
}

function contentTypeFor(key: string): string {
  return key === HEADER_KEY || key === POINTER_KEY ? 'application/json' : 'application/octet-stream'
}

export function createS3VaultStore(options: S3StoreOptions): S3VaultStore {
  const { client, bucket, uid } = options
  const root = vaultRootForUid(uid)

  const store: S3VaultStore = {
    puts: 0,
    heads: 0,

    async get(key) {
      const planned = planVaultObject(uid, { key, op: 'get' })
      if (planned.kind === 'legacyJournalMedia' || planned.kind === 'legacyVoice') {
        throw new StorageError('get of a media object', 400)
      }
      try {
        const res = await client.send(new GetObjectCommand({ Bucket: bucket, Key: planned.storageKey }))
        const limit = planned.kind === 'checkpoint' ? MAX_VAULT_CHECKPOINT_BYTES : MAX_VAULT_OBJECT_BYTES
        if (typeof res.ContentLength === 'number' && res.ContentLength > limit) {
          throw new StorageError('get of an oversized object', 413)
        }
        if (!res.Body || !res.ETag) throw new StorageError('get', 502)
        return { bytes: await res.Body.transformToByteArray(), etag: res.ETag }
      } catch (err) {
        if (err instanceof StorageError) throw err
        if (isMissing(err)) return null
        throw new StorageError('get', statusOf(err))
      }
    },

    async head(key) {
      const planned = planVaultObject(uid, { key, op: 'head' })
      store.heads++
      try {
        const res = await client.send(new HeadObjectCommand({ Bucket: bucket, Key: planned.storageKey }))
        return { bytes: typeof res.ContentLength === 'number' ? res.ContentLength : null }
      } catch (err) {
        if (isMissing(err)) return null
        throw new StorageError('head', statusOf(err))
      }
    },

    async put(key, bytes, condition: PutCondition = {}) {
      if (options.readOnly) throw new StorageError('put during a dry run', 405)
      const planned = planVaultObject(uid, {
        key,
        op: 'put',
        contentType: contentTypeFor(key),
        ...(condition.ifMatch !== undefined ? { ifMatch: condition.ifMatch } : {}),
        ...(condition.ifNoneMatch !== undefined ? { ifNoneMatch: condition.ifNoneMatch } : {}),
      })
      await options.authorizePut(key)
      try {
        const res = await client.send(
          new PutObjectCommand({
            Bucket: bucket,
            Key: planned.storageKey,
            Body: bytes,
            ContentType: planned.contentType,
            ...(planned.ifMatch !== undefined ? { IfMatch: planned.ifMatch } : {}),
            ...(planned.ifNoneMatch !== undefined ? { IfNoneMatch: planned.ifNoneMatch } : {}),
          }),
        )
        if (!res.ETag) throw new StorageError('put', 502)
        store.puts++
        return { etag: res.ETag }
      } catch (err) {
        if (err instanceof StorageError) throw err
        const status = statusOf(err)
        if (status === 412 || status === 409) throw new PreconditionFailedError(key, status)
        throw new StorageError('put', status)
      }
    },

    async list(prefix) {
      if (!prefix.startsWith('vault/')) throw new StorageError('list outside the vault', 400)
      const keys: string[] = []
      let token: string | undefined
      try {
        do {
          const res = await client.send(
            new ListObjectsV2Command({ Bucket: bucket, Prefix: root + prefix, ContinuationToken: token }),
          )
          for (const item of res.Contents ?? []) {
            if (item.Key?.startsWith(root)) keys.push(item.Key.slice(root.length))
          }
          token = res.IsTruncated ? res.NextContinuationToken : undefined
        } while (token)
      } catch (err) {
        throw new StorageError('list', statusOf(err))
      }
      return keys.sort()
    },
  }
  return store
}
