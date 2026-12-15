// An ObjectStore for the vault codec, backed by signed URLs.
//
// Every object request is two steps: ask the API for a signed URL (batched),
// then send the request straight to storage with exactly the headers the API
// returned. The conditional header (`If-Match` or `If-None-Match`) and the
// Content-Type of a put are part of the signature, so a put that drops or
// changes one is rejected by storage.
//
// This module has no Firebase import. The account, the ID token and the fetch
// function are passed in, which keeps it testable and lets `sessionStore.ts`
// bind it to the signed-in user.

import {
  HEADER_KEY,
  POINTER_KEY,
  PreconditionFailedError,
  type ObjectStore,
  type PutCondition,
  type StoredObject,
} from '@argo/vault'
import {
  AccountChangedError,
  ListNotSupportedError,
  MAX_OBJECTS_PER_REQUEST,
  OBJECT_URLS_PATH,
  ObjectUrlError,
  VaultStorageError,
  parseSignedObjectUrl,
  type ObjectUrlRequest,
  type SignedObjectUrl,
} from './objectUrls'

/** A cached URL is not used when it has less than this long to live. */
export const URL_EXPIRY_MARGIN_MS = 30_000

export interface SignedUrlStoreOptions {
  /** The account (Firebase uid) this store belongs to. */
  account: string
  /** The account signed in right now, or null when signed out. Checked before and after every request. */
  currentAccount: () => string | null
  /** The bearer token for the object URL route. Called with `true` once after a 401. */
  getToken: (forceRefresh: boolean) => Promise<string>
  /** Sent with every URL request so the API can refuse a stale storage generation. */
  storageGeneration?: number | (() => number | undefined)
  /** Default `/api/vault/object-urls`. */
  endpoint?: string
  /**
   * The vault format this client writes, sent as `X-Argo-Vault-Format` on the
   * URL request only (never to storage). The API refuses to sign a write for a
   * client that does not state it.
   */
  formatVersion?: number
  /**
   * The migration run this store writes for, sent in the body of every URL
   * request. Once old writers are fenced, the API signs a write only for the run.
   */
  migrationRunId?: string
  /** Default: the global fetch. */
  fetch?: typeof fetch
  /** Clock, for tests. */
  now?: () => number
  /**
   * Optional source of key listings (for example the catalog). Without it
   * `list` throws ListNotSupportedError; see `list` below.
   */
  listKeys?: (prefix: string) => Promise<string[]>
}

interface Waiter {
  request: ObjectUrlRequest
  promise: Promise<SignedObjectUrl>
  resolve: (signed: SignedObjectUrl) => void
  reject: (err: unknown) => void
}

function cacheKey(r: ObjectUrlRequest): string {
  return JSON.stringify([r.op, r.key, r.contentType ?? null, r.ifMatch ?? null, r.ifNoneMatch ?? null])
}

/** The header and the pointer are JSON documents; everything else is opaque bytes. */
export function contentTypeFor(key: string): string {
  return key === HEADER_KEY || key === POINTER_KEY ? 'application/json' : 'application/octet-stream'
}

export class SignedUrlObjectStore implements ObjectStore {
  readonly account: string
  private readonly options: SignedUrlStoreOptions
  private readonly doFetch: typeof fetch
  private readonly now: () => number
  private readonly abort = new AbortController()
  private readonly cache = new Map<string, SignedObjectUrl>()
  private queue = new Map<string, Waiter>()
  private flushScheduled = false
  private closed = false

  constructor(options: SignedUrlStoreOptions) {
    this.options = options
    this.account = options.account
    // Called as a plain function: the browser's fetch throws when invoked as a method of another object.
    this.doFetch = options.fetch ?? ((input, init) => fetch(input, init))
    this.now = options.now ?? Date.now
  }

  /** True until the store is closed or the signed-in account stops matching. */
  get active(): boolean {
    return !this.closed && this.options.currentAccount() === this.account
  }

  /**
   * Stop for good: abort requests in flight, fail queued ones and refuse new
   * ones. Called on sign-out and when a different account signs in.
   */
  dispose(): void {
    if (this.closed) return
    this.closed = true
    this.cache.clear()
    const waiting = [...this.queue.values()]
    this.queue = new Map()
    for (const waiter of waiting) waiter.reject(new AccountChangedError())
    this.abort.abort(new AccountChangedError())
  }

  // --- ObjectStore ---

  async get(key: string): Promise<StoredObject | null> {
    const res = await this.send({ key, op: 'get' })
    if (res.status === 404) return null
    if (res.status !== 200) throw new VaultStorageError(key, 'get', res.status)
    const etag = this.etagOf(res, key, 'get')
    const bytes = new Uint8Array(await res.arrayBuffer())
    this.assertActive()
    return { bytes, etag }
  }

  /**
   * Write an object. A refused condition throws the codec's
   * PreconditionFailedError (412, or 409 while a conflicting write is in
   * flight), which `commit` turns into its typed conflict result.
   *
   * A put without a condition is still sent to the route as asked: the route
   * signs immutable objects with `If-None-Match: *` regardless, and refuses an
   * unconditional put of the pointer or the header.
   */
  async put(key: string, bytes: Uint8Array, condition: PutCondition = {}): Promise<{ etag: string }> {
    const request: ObjectUrlRequest = { key, op: 'put', contentType: contentTypeFor(key) }
    if (condition.ifMatch !== undefined) request.ifMatch = condition.ifMatch
    if (condition.ifNoneMatch !== undefined) request.ifNoneMatch = condition.ifNoneMatch
    const res = await this.send(request, bytes)
    if (res.status === 412 || res.status === 409) throw new PreconditionFailedError(key, res.status)
    if (!res.ok) throw new VaultStorageError(key, 'put', res.status)
    return { etag: this.etagOf(res, key, 'put') }
  }

  /**
   * The object URL route has no list operation, so this store cannot list on
   * its own. In the reference codec only `verifyVault` calls `list` (to find
   * the manifest of an earlier revision while walking the hash chain).
   * `readHeader`, `readVault`, `loadManifestState`, `createVault` and `commit`
   * reach every object through a key named by an authenticated parent and
   * never list. A caller that has another source of keys, such as the catalog,
   * can pass `listKeys`.
   */
  async list(prefix: string): Promise<string[]> {
    this.assertActive()
    if (!this.options.listKeys) throw new ListNotSupportedError(prefix)
    const keys = await this.options.listKeys(prefix)
    this.assertActive()
    return keys.filter((key) => key.startsWith(prefix)).sort()
  }

  // --- Beyond ObjectStore ---

  /** Size and ETag without the body, or null when the key does not exist. */
  async head(key: string): Promise<{ etag: string; bytes: number | null } | null> {
    const res = await this.send({ key, op: 'head' })
    if (res.status === 404) return null
    if (res.status !== 200) throw new VaultStorageError(key, 'head', res.status)
    const length = res.headers.get('content-length')
    return { etag: this.etagOf(res, key, 'head'), bytes: length === null ? null : Number(length) }
  }

  /** Delete an object. The route refuses the header, the pointer, manifests and segments. */
  async delete(key: string): Promise<void> {
    const res = await this.send({ key, op: 'delete' })
    if (!res.ok && res.status !== 404) throw new VaultStorageError(key, 'delete', res.status)
  }

  /**
   * Sign URLs ahead of use, in as few route calls as possible (100 per call).
   * The codec reads and writes objects one after another; calling this first
   * with the keys a manifest names turns one route call per object into one
   * per hundred. URLs are kept until shortly before they expire.
   */
  async prepare(requests: ObjectUrlRequest[]): Promise<void> {
    await Promise.all(requests.map((request) => this.urlFor(request, false)))
  }

  /** `prepare` for reads. */
  prepareGets(keys: string[]): Promise<void> {
    return this.prepare(keys.map((key) => ({ key, op: 'get' as const })))
  }

  /** Fetch several objects, with their URLs signed in batches. Missing keys are null. */
  async getMany(keys: string[], concurrency = 6): Promise<(StoredObject | null)[]> {
    await this.prepareGets(keys)
    const out: (StoredObject | null)[] = new Array(keys.length).fill(null)
    let next = 0
    const worker = async (): Promise<void> => {
      while (next < keys.length) {
        const i = next++
        out[i] = await this.get(keys[i])
      }
    }
    await Promise.all(Array.from({ length: Math.max(1, Math.min(concurrency, keys.length)) }, worker))
    return out
  }

  // --- Internals ---

  private assertActive(): void {
    if (!this.active) {
      // The account is gone for good as far as this store is concerned.
      this.dispose()
      throw new AccountChangedError()
    }
  }

  private etagOf(res: Response, key: string, op: 'get' | 'put' | 'head'): string {
    const etag = res.headers.get('etag')
    if (!etag) {
      // Cross-origin responses hide ETag unless the bucket's CORS rule exposes it.
      throw new VaultStorageError(key, op, 0, `Storage did not expose an ETag for ${key}`)
    }
    return etag
  }

  /** One signed request to storage. A 403 (expired or rejected URL) is retried once with a new URL. */
  private async send(request: ObjectUrlRequest, body?: Uint8Array): Promise<Response> {
    const id = cacheKey(request)
    for (let attempt = 0; ; attempt++) {
      const signed = await this.urlFor(request, attempt > 0)
      // A put URL carries a condition for one write. Do not keep it after use.
      if (request.op !== 'get' && request.op !== 'head') this.cache.delete(id)
      this.assertActive()
      const init: RequestInit = {
        method: signed.method,
        // Exactly what the API returned, nothing added.
        headers: { ...signed.headers },
        signal: this.abort.signal,
        // The pointer changes under the same URL; never answer from the HTTP cache.
        cache: 'no-store',
        credentials: 'omit',
      }
      if (body !== undefined) init.body = body as Uint8Array<ArrayBuffer>
      let res: Response
      try {
        res = await this.doFetch(signed.url, init)
      } catch (err) {
        if (!this.active) throw new AccountChangedError()
        throw err
      }
      this.assertActive()
      if (res.status === 403 && attempt === 0) {
        this.cache.delete(id)
        continue
      }
      return res
    }
  }

  /** A signed URL for one request, from the cache or from the next batch. */
  private urlFor(request: ObjectUrlRequest, fresh: boolean): Promise<SignedObjectUrl> {
    if (!this.active) {
      this.dispose()
      return Promise.reject(new AccountChangedError())
    }
    const id = cacheKey(request)
    if (!fresh) {
      const cached = this.cache.get(id)
      if (cached && cached.expiresAtMs - URL_EXPIRY_MARGIN_MS > this.now()) return Promise.resolve(cached)
    }
    this.cache.delete(id)
    const queued = this.queue.get(id)
    if (queued) return queued.promise
    let resolve!: (signed: SignedObjectUrl) => void
    let reject!: (err: unknown) => void
    const promise = new Promise<SignedObjectUrl>((res, rej) => {
      resolve = res
      reject = rej
    })
    this.queue.set(id, { request, promise, resolve, reject })
    if (!this.flushScheduled) {
      this.flushScheduled = true
      // Requests made in the same turn share a batch.
      queueMicrotask(() => {
        this.flushScheduled = false
        this.flush()
      })
    }
    return promise
  }

  private flush(): void {
    const waiting = [...this.queue.entries()]
    this.queue = new Map()
    for (let i = 0; i < waiting.length; i += MAX_OBJECTS_PER_REQUEST) {
      const batch = waiting.slice(i, i + MAX_OBJECTS_PER_REQUEST)
      this.requestBatch(batch.map(([, waiter]) => waiter.request)).then(
        (signed) => {
          batch.forEach(([id, waiter], index) => {
            this.cache.set(id, signed[index])
            waiter.resolve(signed[index])
          })
        },
        (err) => {
          for (const [, waiter] of batch) waiter.reject(err)
        },
      )
    }
  }

  private async postUrls(token: string, requests: ObjectUrlRequest[]): Promise<Response> {
    this.assertActive()
    const generation =
      typeof this.options.storageGeneration === 'function'
        ? this.options.storageGeneration()
        : this.options.storageGeneration
    const body: Record<string, unknown> = { objects: requests }
    if (generation !== undefined) body.storageGeneration = generation
    if (this.options.migrationRunId !== undefined) body.migrationRunId = this.options.migrationRunId
    const headers: Record<string, string> = { authorization: `Bearer ${token}`, 'content-type': 'application/json' }
    if (this.options.formatVersion !== undefined) headers['x-argo-vault-format'] = String(this.options.formatVersion)
    try {
      return await this.doFetch(this.options.endpoint ?? OBJECT_URLS_PATH, {
        method: 'POST',
        headers,
        body: JSON.stringify(body),
        signal: this.abort.signal,
        cache: 'no-store',
      })
    } catch (err) {
      if (!this.active) throw new AccountChangedError()
      throw err
    }
  }

  /** One call to the object URL route for at most 100 objects. */
  private async requestBatch(requests: ObjectUrlRequest[]): Promise<SignedObjectUrl[]> {
    this.assertActive()
    let token = await this.options.getToken(false)
    let res = await this.postUrls(token, requests)
    if (res.status === 401) {
      this.assertActive()
      token = await this.options.getToken(true)
      res = await this.postUrls(token, requests)
    }
    this.assertActive()
    let payload: unknown = null
    try {
      payload = await res.json()
    } catch {
      // A non-JSON body is handled as a failed response below.
    }
    this.assertActive()
    const fields = (typeof payload === 'object' && payload !== null ? payload : {}) as Record<string, unknown>
    if (!res.ok) {
      const index = typeof fields.index === 'number' ? fields.index : null
      throw new ObjectUrlError(
        res.status,
        typeof fields.error === 'string' ? fields.error : `Object URL request failed with status ${res.status}`,
        typeof fields.code === 'string' ? fields.code : null,
        index === null ? null : (requests[index]?.key ?? null),
      )
    }
    const objects = fields.objects
    if (!Array.isArray(objects) || objects.length !== requests.length) {
      throw new ObjectUrlError(502, 'Object URL response does not match the request')
    }
    return requests.map((asked, index) => parseSignedObjectUrl(objects[index], asked))
  }
}
