// TEST SUPPORT ONLY. A fetch function that plays both the object URL route and
// the storage behind it, with the rules the real ones enforce: at most 100
// objects per call, conditional pointer and header puts, `If-None-Match: *` on
// every immutable put, signed headers that must be sent unchanged, URLs that
// expire, and S3 conditional write semantics (412).

import { readdir, readFile } from 'node:fs/promises'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { contentEtag, HEADER_KEY, POINTER_KEY } from '@argo/vault'
import type { ObjectUrlRequest, SignedObjectUrl } from '../storage/objectUrls'

export const FIXTURES = fileURLToPath(new URL('../../../../../packages/argo-vault/fixtures/v1', import.meta.url))
export const ROUTE = '/api/vault/object-urls'
const STORAGE_ORIGIN = 'https://storage.test'

async function walk(dir: string, prefix = ''): Promise<string[]> {
  const out: string[] = []
  for (const entry of await readdir(dir, { withFileTypes: true })) {
    const key = prefix === '' ? entry.name : `${prefix}/${entry.name}`
    if (entry.isDirectory()) out.push(...(await walk(join(dir, entry.name), key)))
    else out.push(key)
  }
  return out.sort()
}

/** Every object of a fixture vault, keyed by its root-relative key. */
export async function fixtureObjects(name: 'main' | 'format-v2'): Promise<Map<string, Uint8Array>> {
  const root = join(FIXTURES, name)
  const out = new Map<string, Uint8Array>()
  for (const key of await walk(root)) out.set(key, new Uint8Array(await readFile(join(root, key))))
  return out
}

export interface RouteCall {
  headers: Record<string, string>
  body: { storageGeneration?: number; objects: ObjectUrlRequest[] }
}

export interface StorageCall {
  method: string
  key: string
  url: string
  headers: Record<string, string>
  status: number
}

function headersOf(init?: RequestInit): Record<string, string> {
  const out: Record<string, string> = {}
  new Headers(init?.headers).forEach((value, name) => {
    out[name] = value
  })
  return out
}

function lowerCased(headers: Record<string, string>): Record<string, string> {
  return Object.fromEntries(Object.entries(headers).map(([name, value]) => [name.toLowerCase(), value]))
}

export class FakeVaultBackend {
  readonly objects = new Map<string, { bytes: Uint8Array; etag: string }>()
  readonly routeCalls: RouteCall[] = []
  readonly storageCalls: StorageCall[] = []
  /** Requests whose headers differed from the signed ones. Must stay empty. */
  readonly headerViolations: string[] = []
  nowMs = 1_800_000_000_000
  /** When set, the route answers this status once. */
  routeStatusOnce: number | null = null
  /** When true, storage answers 403 to everything. */
  denyAll = false
  /** When false, storage responses carry no ETag header. */
  exposeEtag = true
  /** Runs before each storage request is answered. */
  beforeStorage: ((call: { method: string; key: string }) => void | Promise<void>) | null = null
  private issued = new Map<string, { request: ObjectUrlRequest; headers: Record<string, string>; expiresAtMs: number }>()
  private serial = 0

  get calls(): number {
    return this.routeCalls.length + this.storageCalls.length
  }

  async load(objects: Map<string, Uint8Array>): Promise<void> {
    for (const [key, bytes] of objects) this.objects.set(key, { bytes, etag: await contentEtag(bytes) })
  }

  /** Make every URL issued so far unusable, as if 15 minutes had passed. */
  expireIssuedUrls(): void {
    for (const entry of this.issued.values()) entry.expiresAtMs = 0
  }

  readonly fetch: typeof fetch = async (input, init) => {
    const url = typeof input === 'string' ? input : input instanceof URL ? input.href : input.url
    if (init?.signal?.aborted) throw init.signal.reason
    if (url === ROUTE) return this.route(init)
    return this.storage(url, init)
  }

  private route(init?: RequestInit): Response {
    const body = JSON.parse(String(init?.body)) as RouteCall['body']
    this.routeCalls.push({ headers: headersOf(init), body })
    if (this.routeStatusOnce !== null) {
      const status = this.routeStatusOnce
      this.routeStatusOnce = null
      return Response.json({ error: 'refused' }, { status })
    }
    const refuse = (code: string, index?: number) =>
      Response.json({ error: code, code, ...(index === undefined ? {} : { index }) }, { status: 400 })
    if (body.objects.length === 0) return refuse('invalid_request')
    if (body.objects.length > 100) return refuse('too_many_objects')
    const signed: SignedObjectUrl[] = []
    for (const [index, request] of body.objects.entries()) {
      const headers: Record<string, string> = {}
      if (request.op === 'put') {
        const mutable = request.key === HEADER_KEY || request.key === POINTER_KEY
        headers['Content-Type'] = request.contentType ?? 'application/octet-stream'
        if (mutable && request.ifMatch !== undefined) headers['If-Match'] = request.ifMatch
        else if (mutable && request.ifNoneMatch === undefined) return refuse('condition_required', index)
        else if (!mutable && request.ifMatch !== undefined) return refuse('invalid_condition', index)
        else headers['If-None-Match'] = '*'
      } else if (request.contentType !== undefined || request.ifMatch !== undefined || request.ifNoneMatch !== undefined) {
        return refuse('invalid_condition', index)
      }
      const url = `${STORAGE_ORIGIN}/users/fixture/${request.key}?X-Sig=${++this.serial}`
      const expiresAtMs = this.nowMs + 900_000
      this.issued.set(url, { request, headers, expiresAtMs })
      signed.push({
        key: request.key,
        op: request.op,
        method: request.op.toUpperCase() as SignedObjectUrl['method'],
        url,
        headers,
        expiresAtMs,
      })
    }
    return Response.json({ objects: signed })
  }

  private async storage(url: string, init?: RequestInit): Promise<Response> {
    const method = init?.method ?? 'GET'
    const issued = this.issued.get(url)
    const key = issued?.request.key ?? url
    const sent = headersOf(init)
    await this.beforeStorage?.({ method, key })
    const answer = (status: number, body: Uint8Array | null = null, etag?: string): Response => {
      this.storageCalls.push({ method, key, url, headers: sent, status })
      const headers: Record<string, string> = {}
      if (etag !== undefined && this.exposeEtag) headers.ETag = etag
      return new Response(body as Uint8Array<ArrayBuffer> | null, { status, headers })
    }
    if (!issued || this.denyAll || issued.expiresAtMs <= this.nowMs) return answer(403)
    if (method !== issued.request.op.toUpperCase()) return answer(403)
    if (JSON.stringify(sent) !== JSON.stringify(lowerCased(issued.headers))) {
      this.headerViolations.push(`${method} ${key}: sent ${JSON.stringify(sent)}`)
      return answer(403)
    }
    const current = this.objects.get(key)
    if (method === 'GET' || method === 'HEAD') {
      if (!current) return answer(404)
      return answer(200, method === 'GET' ? current.bytes : null, current.etag)
    }
    if (method === 'DELETE') {
      this.objects.delete(key)
      return answer(204)
    }
    if (sent['if-none-match'] === '*' && current) return answer(412)
    if (sent['if-match'] !== undefined && (!current || current.etag !== sent['if-match'])) return answer(412)
    const bytes = new Uint8Array(await new Response(init?.body).arrayBuffer())
    const etag = await contentEtag(bytes)
    this.objects.set(key, { bytes, etag })
    return answer(200, null, etag)
  }
}
