import {
  DeleteObjectCommand,
  GetObjectCommand,
  HeadObjectCommand,
  PutObjectCommand,
  type S3Client,
} from '@aws-sdk/client-s3'
import { getSignedUrl } from '@aws-sdk/s3-request-presigner'

/**
 * Signed URLs for the objects of a portable journal vault.
 *
 * Keys in requests are root-relative. The root is always `users/<uid>/`, built
 * here from the authenticated uid, so a request can never name another
 * account's objects. Every key must match one of the shapes of the vault
 * layout below; anything else is refused before a URL is signed.
 *
 * Writes are conditional. The pointer and the header are only replaced with
 * `If-Match: "<etag>"` (or created with `If-None-Match: *`), and every
 * immutable object is created with `If-None-Match: *`. The conditional header
 * is part of the signature and is not moved into the query string, so the URL
 * only works when the client sends exactly that header.
 */

export const MAX_OBJECTS_PER_REQUEST = 100
/** Lifetime of every signed URL. Fixed by the server, not by the request. */
export const URL_EXPIRY_SECONDS = 900
export const MAX_KEY_LENGTH = 512

export type VaultObjectOp = 'get' | 'head' | 'put' | 'delete'
export type VaultHttpMethod = 'GET' | 'HEAD' | 'PUT' | 'DELETE'

export type VaultKeyKind =
  | 'header'
  | 'pointer'
  | 'manifest'
  | 'segment'
  | 'checkpoint'
  | 'object'
  | 'legacyJournalMedia'
  | 'itemFile'
  | 'legacyVoice'

export type VaultObjectErrorCode =
  | 'invalid_request'
  | 'too_many_objects'
  | 'invalid_owner'
  | 'invalid_key'
  | 'invalid_op'
  | 'invalid_condition'
  | 'invalid_content_type'
  | 'condition_required'
  | 'delete_refused'
  | 'put_refused'

export class VaultObjectError extends Error {
  readonly httpStatus = 400
  constructor(
    readonly code: VaultObjectErrorCode,
    message: string,
    /** Position of the offending entry in `objects`, when there is one. */
    readonly index?: number,
  ) {
    super(message)
    this.name = 'VaultObjectError'
  }
}

export interface VaultObjectRequest {
  key: string
  op: VaultObjectOp
  contentType?: string
  ifMatch?: string
  ifNoneMatch?: string
}

export interface PlannedVaultObject {
  /** Root-relative key, exactly as requested. */
  key: string
  /** Full bucket key: `users/<uid>/<key>`. */
  storageKey: string
  kind: VaultKeyKind
  op: VaultObjectOp
  method: VaultHttpMethod
  contentType?: string
  ifMatch?: string
  ifNoneMatch?: '*'
}

export interface SignedVaultObject {
  key: string
  op: VaultObjectOp
  method: VaultHttpMethod
  url: string
  /** Headers the client must send with the request, with these exact values. */
  headers: Record<string, string>
  expiresAtMs: number
}

const KEY_SHAPES: ReadonlyArray<readonly [VaultKeyKind, RegExp]> = [
  ['itemFile', /^vault\/items\/[0-9a-f]{64}\/[1-9][0-9]{0,11}\/[0-9a-f]{64}$/],
  ['header', /^vault\/vault\.json$/],
  ['pointer', /^vault\/current$/],
  ['manifest', /^vault\/manifests\/[0-9]{12}-[A-Za-z0-9-]{8,64}$/],
  ['segment', /^vault\/segments\/[0-9a-f]{2}\/[0-9a-f]{32}$/],
  ['checkpoint', /^vault\/checkpoints\/[0-9]{12}-[0-9a-f]{32}$/],
  ['object', /^vault\/objects\/[0-9a-f]{2}\/[0-9a-f]{32}$/],
  // Media written before the vault existed. It stays where it is.
  ['legacyJournalMedia', /^journals\/[A-Za-z0-9_-]{1,128}\/[A-Za-z0-9_-][A-Za-z0-9._-]{0,199}$/],
  ['legacyVoice', /^voice\/[A-Za-z0-9_-][A-Za-z0-9._-]{0,199}$/],
]

const METHODS: Record<VaultObjectOp, VaultHttpMethod> = {
  get: 'GET',
  head: 'HEAD',
  put: 'PUT',
  delete: 'DELETE',
}

/** One strong entity tag: a quoted string, no weak prefix, no list, no `*`. */
const ETAG = /^"[A-Za-z0-9._+/=-]{1,128}"$/
const CONTENT_TYPE = /^[a-z0-9][a-z0-9!#$&^_.+-]{0,63}\/[a-z0-9][a-z0-9!#$&^_.+-]{0,63}$/
const DEFAULT_CONTENT_TYPE = 'application/octet-stream'
const UID = /^[A-Za-z0-9][A-Za-z0-9:_.@-]{0,127}$/

/** Classify a root-relative key, or return null when it is not a vault key. */
export function classifyVaultKey(key: unknown): VaultKeyKind | null {
  if (typeof key !== 'string' || key.length === 0 || key.length > MAX_KEY_LENGTH) return null
  // The shapes below already exclude these; the explicit checks keep the rule
  // readable and hold even if a shape is loosened later.
  if (key.startsWith('/') || key.includes('\\') || key.includes('%')) return null
  const segments = key.split('/')
  if (segments.some(segment => segment === '' || segment === '.' || segment === '..')) return null
  for (const [kind, shape] of KEY_SHAPES) {
    if (shape.test(key)) return kind
  }
  return null
}

/** `users/<uid>/`, from the authenticated uid only. */
export function vaultRootForUid(uid: unknown): string {
  if (typeof uid !== 'string' || !UID.test(uid) || uid.includes('..')) {
    throw new VaultObjectError('invalid_owner', 'Invalid account')
  }
  return `users/${uid}/`
}

function has(value: unknown): boolean {
  return value !== undefined && value !== null
}

/**
 * Check one requested object and decide what will be signed. Throws a
 * VaultObjectError when the request breaks a rule; never signs anything.
 */
export function planVaultObject(uid: string, request: unknown, index?: number): PlannedVaultObject {
  const root = vaultRootForUid(uid)
  if (typeof request !== 'object' || request === null || Array.isArray(request)) {
    throw new VaultObjectError('invalid_request', 'Each object must be a JSON object', index)
  }
  const { key, op, contentType, ifMatch, ifNoneMatch } = request as Record<string, unknown>

  if (typeof op !== 'string' || !Object.prototype.hasOwnProperty.call(METHODS, op)) {
    throw new VaultObjectError('invalid_op', 'op must be get, head, put or delete', index)
  }
  const operation = op as VaultObjectOp
  const kind = classifyVaultKey(key)
  if (kind === null) {
    throw new VaultObjectError('invalid_key', 'Key is not part of the vault layout', index)
  }
  const relativeKey = key as string
  if (kind === 'itemFile' && operation !== 'get' && operation !== 'head') {
    throw new VaultObjectError(operation === 'put' ? 'put_refused' : 'delete_refused', 'Only the catalog can change item files', index)
  }
  const planned: PlannedVaultObject = {
    key: relativeKey,
    storageKey: root + (kind === 'itemFile' ? relativeKey.split('/').slice(0,3).join('/') : relativeKey),
    kind,
    op: operation,
    method: METHODS[operation],
  }

  if (operation !== 'put') {
    if (has(ifMatch) || has(ifNoneMatch) || has(contentType)) {
      throw new VaultObjectError(
        'invalid_condition',
        'ifMatch, ifNoneMatch and contentType are only accepted on put',
        index,
      )
    }
    if (
      operation === 'delete' &&
      (kind === 'header' || kind === 'pointer' || kind === 'manifest' || kind === 'segment')
    ) {
      throw new VaultObjectError('delete_refused', `A vault ${kind} cannot be deleted`, index)
    }
    return planned
  }

  if (kind === 'legacyJournalMedia' || kind === 'legacyVoice') {
    throw new VaultObjectError('put_refused', 'New objects are written under vault/objects/', index)
  }

  if (has(contentType)) {
    if (typeof contentType !== 'string' || !CONTENT_TYPE.test(contentType)) {
      throw new VaultObjectError('invalid_content_type', 'Invalid contentType', index)
    }
    planned.contentType = contentType
  } else {
    planned.contentType = DEFAULT_CONTENT_TYPE
  }

  if (has(ifMatch) && has(ifNoneMatch)) {
    throw new VaultObjectError('invalid_condition', 'Send ifMatch or ifNoneMatch, not both', index)
  }
  if (has(ifNoneMatch) && ifNoneMatch !== '*') {
    throw new VaultObjectError('invalid_condition', 'ifNoneMatch must be "*"', index)
  }
  if (has(ifMatch) && (typeof ifMatch !== 'string' || !ETAG.test(ifMatch))) {
    throw new VaultObjectError('invalid_condition', 'ifMatch must be one quoted entity tag', index)
  }

  if (kind === 'pointer' || kind === 'header') {
    // Mutable objects: replaced against the entity tag that was read, or
    // created when nothing is there yet. Never written blind.
    if (has(ifMatch)) planned.ifMatch = ifMatch as string
    else if (has(ifNoneMatch)) planned.ifNoneMatch = '*'
    else {
      throw new VaultObjectError(
        'condition_required',
        `A put of the vault ${kind} needs ifMatch, or ifNoneMatch "*" for the first write`,
        index,
      )
    }
    return planned
  }

  // Immutable objects: only ever created.
  if (has(ifMatch)) {
    throw new VaultObjectError('invalid_condition', `A vault ${kind} is immutable; ifMatch is not accepted`, index)
  }
  planned.ifNoneMatch = '*'
  return planned
}

/** Check a whole batch. The first broken rule rejects the batch. */
export function planVaultObjects(uid: string, objects: unknown): PlannedVaultObject[] {
  vaultRootForUid(uid)
  if (!Array.isArray(objects) || objects.length === 0) {
    throw new VaultObjectError('invalid_request', 'Missing objects array')
  }
  if (objects.length > MAX_OBJECTS_PER_REQUEST) {
    throw new VaultObjectError('too_many_objects', `At most ${MAX_OBJECTS_PER_REQUEST} objects per request`)
  }
  return objects.map((object, index) => planVaultObject(uid, object, index))
}

export interface SignOptions {
  client: S3Client
  bucket: string
  /** Clock, for tests. */
  nowMs?: number
}

/** Sign one planned object. No network call is made. */
export async function signVaultObject(planned: PlannedVaultObject, options: SignOptions): Promise<SignedVaultObject> {
  const { client, bucket } = options
  const target = { Bucket: bucket, Key: planned.storageKey }
  const headers: Record<string, string> = {}
  // Headers that must be covered by the signature and must stay request
  // headers (never query parameters).
  const pinned = new Set<string>()

  let command
  if (planned.op === 'put') {
    const contentType = planned.contentType ?? DEFAULT_CONTENT_TYPE
    headers['Content-Type'] = contentType
    pinned.add('content-type')
    if (planned.ifMatch !== undefined) {
      headers['If-Match'] = planned.ifMatch
      pinned.add('if-match')
    } else if (planned.ifNoneMatch !== undefined) {
      headers['If-None-Match'] = planned.ifNoneMatch
      pinned.add('if-none-match')
    } else {
      // planVaultObject always sets one; refuse instead of signing a blind put.
      throw new VaultObjectError('condition_required', 'A put must be conditional')
    }
    const put = new PutObjectCommand({
      ...target,
      ContentType: contentType,
      IfMatch: planned.ifMatch,
      IfNoneMatch: planned.ifNoneMatch,
    })
    // The SDK adds a CRC32 of the (empty) presign-time body. The real body is
    // not known here, so that value would be wrong for every upload. Vault
    // objects carry their own SHA-256 in the manifest instead.
    put.middlewareStack.add(
      next => async args => {
        const request = args.request as { headers?: Record<string, string> }
        if (request.headers) {
          for (const name of Object.keys(request.headers)) {
            const lower = name.toLowerCase()
            if (lower.startsWith('x-amz-checksum-') || lower === 'x-amz-sdk-checksum-algorithm') {
              delete request.headers[name]
            }
          }
        }
        return next(args)
      },
      { step: 'build', priority: 'low', name: 'vaultDropPresignChecksum' },
    )
    command = put
  } else if (planned.op === 'get') {
    command = new GetObjectCommand(target)
  } else if (planned.op === 'head') {
    command = new HeadObjectCommand(target)
  } else {
    command = new DeleteObjectCommand(target)
  }

  const nowMs = options.nowMs ?? Date.now()
  const url = await getSignedUrl(client, command, {
    expiresIn: URL_EXPIRY_SECONDS,
    signingDate: new Date(nowMs),
    signableHeaders: pinned,
    unhoistableHeaders: pinned,
  })

  // Fail closed: a conditional put whose condition is not in the signature
  // would let the client drop the header and overwrite blindly.
  const signed = signedHeadersOf(url)
  const query = queryNamesOf(url)
  for (const name of pinned) {
    if (!signed.includes(name) || query.includes(name)) {
      throw new Error(`Signed URL does not bind the ${name} header`)
    }
  }

  return {
    key: planned.key,
    op: planned.op,
    method: planned.method,
    url,
    headers,
    expiresAtMs: nowMs + URL_EXPIRY_SECONDS * 1000,
  }
}

/** Validate a batch for one account and sign every object in it. */
export async function createVaultObjectUrls(
  uid: string,
  objects: unknown,
  options: SignOptions,
): Promise<SignedVaultObject[]> {
  const planned = planVaultObjects(uid, objects)
  const nowMs = options.nowMs ?? Date.now()
  return Promise.all(planned.map(object => signVaultObject(object, { ...options, nowMs })))
}

/** Lower-case header names covered by the signature of a presigned URL. */
export function signedHeadersOf(url: string): string[] {
  const value = new URL(url).searchParams.get('X-Amz-SignedHeaders') ?? ''
  return value.split(';').filter(Boolean)
}

function queryNamesOf(url: string): string[] {
  return [...new URL(url).searchParams.keys()].map(name => name.toLowerCase())
}
