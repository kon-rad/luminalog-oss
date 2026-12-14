// The storage boundary. A vault needs four operations from a provider: get,
// conditional put, list by prefix, and an opaque entity tag per object. S3
// compatible stores provide them; so do the two implementations in this package.

import { sha256Hex } from './bytes.ts'
import { PreconditionFailedError } from './errors.ts'

export interface StoredObject {
  bytes: Uint8Array
  /** Opaque entity tag, passed back unchanged as `ifMatch`. */
  etag: string
}

export interface PutCondition {
  /** Write only when the current object has exactly this etag (HTTP If-Match). */
  ifMatch?: string
  /** Write only when no object exists at the key (HTTP If-None-Match: *). */
  ifNoneMatch?: '*'
}

export interface ObjectStore {
  /** The object and its etag, or null when the key does not exist. */
  get(key: string): Promise<StoredObject | null>
  /**
   * Write an object. With a condition that does not hold, throws
   * PreconditionFailedError (HTTP 412, or 409 while a conflicting write is in
   * flight) and changes nothing.
   */
  put(key: string, bytes: Uint8Array, condition?: PutCondition): Promise<{ etag: string }>
  /** Every key that starts with `prefix`, sorted. */
  list(prefix: string): Promise<string[]>
}

export async function contentEtag(bytes: Uint8Array): Promise<string> {
  return `"${(await sha256Hex(bytes)).slice(0, 32)}"`
}

/** In-memory store for tests and for staging. Counts writes so tests can assert "no write happened". */
export class MemoryObjectStore implements ObjectStore {
  private readonly objects = new Map<string, StoredObject>()
  /** Number of successful puts since construction. */
  writes = 0

  async get(key: string): Promise<StoredObject | null> {
    const found = this.objects.get(key)
    return found ? { bytes: found.bytes.slice(), etag: found.etag } : null
  }

  async put(key: string, bytes: Uint8Array, condition: PutCondition = {}): Promise<{ etag: string }> {
    const etag = await contentEtag(bytes)
    // Check after the await so check and write happen in one synchronous step.
    const current = this.objects.get(key)
    if (condition.ifNoneMatch === '*' && current) throw new PreconditionFailedError(key)
    if (condition.ifMatch !== undefined && (!current || current.etag !== condition.ifMatch)) {
      throw new PreconditionFailedError(key)
    }
    this.objects.set(key, { bytes: bytes.slice(), etag })
    this.writes++
    return { etag }
  }

  async list(prefix: string): Promise<string[]> {
    return [...this.objects.keys()].filter((k) => k.startsWith(prefix)).sort()
  }

  /** Copy every object, for example to fork a vault in a concurrency test. */
  clone(): MemoryObjectStore {
    const copy = new MemoryObjectStore()
    for (const [k, v] of this.objects) copy.objects.set(k, { bytes: v.bytes.slice(), etag: v.etag })
    return copy
  }
}
