// The contract of POST /v1/vault/object-urls (reached through the same-origin
// proxy at /api/vault/object-urls) and the typed failures of the storage layer.
//
// Request:  { storageGeneration?, objects: [{ key, op, contentType?, ifMatch?, ifNoneMatch? }] }
// Response: { objects: [{ key, op, method, url, headers, expiresAtMs }] }
// Error:    { error, code?, index? } with a 4xx status
//
// What the route enforces, so that the client does not have to guess:
// - Keys are root-relative. The server adds `users/<uid>/` from the ID token.
// - A put of `vault/current` or `vault/vault.json` must carry `ifMatch` (the
//   quoted strong ETag exactly as storage returned it) or `ifNoneMatch: "*"`.
// - A put of any other object is always signed with `If-None-Match: *`.
// - Content-Type is part of the signature of every put.
// - At most 100 objects per call. URLs live 900 seconds.
// - There is no list operation.

import { VaultError } from '@argo/vault'

export const OBJECT_URLS_PATH = '/api/vault/object-urls'
export const MAX_OBJECTS_PER_REQUEST = 100

export type ObjectUrlOp = 'get' | 'head' | 'put' | 'delete'

export interface ObjectUrlRequest {
  key: string
  op: ObjectUrlOp
  /** Puts only. */
  contentType?: string
  /** Puts only. The quoted ETag, unchanged. */
  ifMatch?: string
  /** Puts only. */
  ifNoneMatch?: '*'
}

export interface SignedObjectUrl {
  key: string
  op: ObjectUrlOp
  method: 'GET' | 'HEAD' | 'PUT' | 'DELETE'
  url: string
  /** The request must carry exactly these headers with exactly these values. */
  headers: Record<string, string>
  expiresAtMs: number
}

/** The signed-in account is no longer the one this store was opened for, or the store was closed. */
export class AccountChangedError extends VaultError {
  constructor() {
    super('The signed-in account changed; the vault request was discarded')
  }
}

/** The object URL route refused the request (bad key, missing condition, too many objects) or failed. */
export class ObjectUrlError extends VaultError {
  readonly status: number
  /** The route's machine-readable code, for example `condition_required`. */
  readonly code: string | null
  /** The key of the refused entry, when the route named one. */
  readonly key: string | null
  constructor(status: number, message: string, code: string | null = null, key: string | null = null) {
    super(message)
    this.status = status
    this.code = code
    this.key = key
  }
}

/** Storage answered a signed request with a status the store has no meaning for. */
export class VaultStorageError extends VaultError {
  readonly key: string
  readonly op: ObjectUrlOp
  /** HTTP status, or 0 when the response was unusable for another reason. */
  readonly status: number
  constructor(key: string, op: ObjectUrlOp, status: number, message?: string) {
    super(message ?? `Storage ${op} of ${key} failed with status ${status}`)
    this.key = key
    this.op = op
    this.status = status
  }
}

/**
 * `list` was called on a store that cannot list. The object URL route has no
 * list operation, and the web read and commit paths never need one.
 */
export class ListNotSupportedError extends VaultError {
  readonly prefix: string
  constructor(prefix: string) {
    super(`Listing "${prefix}" is not available through signed URLs`)
    this.prefix = prefix
  }
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value)
}

/** Check that a response entry has the documented shape and answers the entry that was asked. */
export function parseSignedObjectUrl(value: unknown, asked: ObjectUrlRequest): SignedObjectUrl {
  const bad = () => new ObjectUrlError(502, `Malformed object URL response for ${asked.key}`, null, asked.key)
  if (!isRecord(value)) throw bad()
  const { key, op, method, url, headers, expiresAtMs } = value
  if (key !== asked.key || op !== asked.op) throw bad()
  if (method !== 'GET' && method !== 'HEAD' && method !== 'PUT' && method !== 'DELETE') throw bad()
  if (typeof url !== 'string' || url === '') throw bad()
  if (typeof expiresAtMs !== 'number' || !Number.isFinite(expiresAtMs)) throw bad()
  if (!isRecord(headers)) throw bad()
  const sent: Record<string, string> = {}
  for (const [name, headerValue] of Object.entries(headers)) {
    if (typeof headerValue !== 'string') throw bad()
    sent[name] = headerValue
  }
  return { key, op: asked.op, method, url, headers: sent, expiresAtMs }
}
