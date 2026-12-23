// Markdown v1 is an opt-in protocol. Never mix these objects with v1 segments or v2 rows.
import { fromUtf8, sha256Hex, utf8 } from './bytes.ts'
import { isFieldEnvelope, openField, sealField } from './envelope.ts'
import { decryptLLM1, encryptLLM1 } from './media.ts'
import { FormatError, IntegrityError, PreconditionFailedError } from './errors.ts'
import type { ObjectStore } from './store.ts'

export type DocumentKind = 'entry' | 'conversation'
export interface DocumentRef { kind: DocumentKind; id: string }
export interface AssetRef {
  digest: string
  name: string
  mime: string
  bytes: number
}
export interface MarkdownMessage {
  id: string
  author: string
  atMs: number
  text: string
  meta?: Record<string, unknown>
}
interface Common extends DocumentRef {
  title: string
  createdAtMs: number
  updatedAtMs: number
  assets: AssetRef[]
  meta?: Record<string, unknown>
}
export type MarkdownDocument = Common & (
  { kind: 'entry'; body: string } |
  { kind: 'conversation'; messages: MarkdownMessage[] }
)
export interface MarkdownVersion extends DocumentRef {
  revision: number
  etag: string
  document: MarkdownDocument | null
}

const prefix = 'vault/markdown/v1/'
const hash = /^[0-9a-f]{64}$/
const marker = '<!--argo-message:'
function requireValid(value: unknown): asserts value {
  if (!value) throw new FormatError('Invalid Markdown v1 document')
}
function id(value: string) {
  requireValid(typeof value === 'string' && /^[A-Za-z0-9_-]{1,128}$/.test(value))
  return value
}
function timestamp(value: number) {
  return Number.isSafeInteger(value) && value >= 0
}
function record(v: unknown): v is Record<string, unknown> {
  return !!v && typeof v === 'object' && !Array.isArray(v)
}
function validateAsset(a: AssetRef) {
  requireValid(record(a) && typeof a.digest === 'string' && hash.test(a.digest) &&
    typeof a.name === 'string' && a.name.length && !/[\\/\x00-\x1f]/.test(a.name) &&
    a.name !== '.' && a.name !== '..' && timestamp(a.bytes) &&
    typeof a.mime === 'string' && /^[\w.+-]+\/[\w.+-]+$/.test(a.mime))
}
function validateRef(ref: DocumentRef) {
  requireValid(ref && (ref.kind === 'entry' || ref.kind === 'conversation'))
  id(ref.id)
}
function validate(d: MarkdownDocument) {
  validateRef(d)
  requireValid(typeof d.title === 'string' && timestamp(d.createdAtMs) &&
    timestamp(d.updatedAtMs) && d.updatedAtMs >= d.createdAtMs &&
    Array.isArray(d.assets) && (d.meta === undefined || record(d.meta)))
  d.assets.forEach(validateAsset)
  if (d.kind === 'entry') {
    requireValid(typeof d.body === 'string' && !('messages' in d))
    return
  }
  requireValid(Array.isArray(d.messages) && !('body' in d))
  const seen = new Set<string>()
  for (const m of d.messages) {
    requireValid(record(m) && !seen.has(id(m.id)) && timestamp(m.atMs) &&
      typeof m.author === 'string' && m.author.length && typeof m.text === 'string' &&
      (m.meta === undefined || record(m.meta)))
    seen.add(m.id)
  }
}

export function markdownPath(target: DocumentRef | AssetRef): string {
  if ('digest' in target) {
    validateAsset(target)
    return 'assets/' + target.digest
  }
  validateRef(target)
  return (target.kind === 'entry' ? 'entries/' : 'conversations/') + target.id + '.md'
}
export function markdownLink(target: DocumentRef | AssetRef, label: string): string {
  const image = 'digest' in target && target.mime.startsWith('image/')
  const escaped = label.replace(/[\r\n]/g, ' ').replace(/[\\[\]]/g, '\\$&')
  return (image ? '!' : '') + '[' + escaped + '](../' + markdownPath(target) + ')'
}

// Resolve parsed Markdown destinations only. Never open an arbitrary URI or
// filesystem path. Only this document's authenticated descriptors grant access.
export function resolveMarkdownLink(d: MarkdownDocument, href: string): DocumentRef | AssetRef | null {
  const match = /^\.\.\/(entries|conversations)\/([A-Za-z0-9_-]{1,128})\.md$/.exec(href)
  if (match) return { kind: match[1] === 'entries' ? 'entry' : 'conversation', id: match[2]! }
  return d.assets.find(asset => href === '../' + markdownPath(asset)) ?? null
}

// The marker is escaped only at line starts. Prefix one extra backslash even
// when there are existing backslashes, so quoted transcripts round-trip.
// Escape runs of hyphens only. Single minus signs are significant in JSON numbers.
const reserved = /(?<=^|\n)(\\*)(?=<!--argo-message:)/g
export function encodeMarkdown(d: MarkdownDocument): string {
  validate(d)
  const header = (fields: object) => '---\n' + JSON.stringify({ ...fields, format: 'argo-md/1' }) + '\n---\n'
  if (d.kind === 'entry') {
    const { body, ...fields } = d
    return header(fields) + body
  }
  const { messages, ...fields } = d
  return header(fields) + messages.map(({ text, ...m }) =>
    marker + JSON.stringify(m).replace(/--+/g, run => '\\u002d'.repeat(run.length)) + '-->\n' +
    text.replace(reserved, '\\$1') + '\n\n').join('')
}

export function decodeMarkdown(source: string): MarkdownDocument {
  const match = /^---\n([^\n]+)\n---\n/.exec(source)
  requireValid(match)
  const header = JSON.parse(match[1]!)
  requireValid(record(header) && header.format === 'argo-md/1' && !('body' in header) && !('messages' in header))
  delete header.format
  const body = source.slice(match[0].length)
  const messages: MarkdownMessage[] = []
  if (header.kind === 'conversation' && body.length) {
    const blocks = body.split(/(?<=^|\n)<!--argo-message:/)
    requireValid(blocks.shift() === '')
    for (const block of blocks) {
      const end = block.indexOf('-->\n')
      requireValid(end > 0 && !block.slice(0, end).includes('\n') && block.endsWith('\n\n') && block.length >= end + 6)
      const m = JSON.parse(block.slice(0, end))
      requireValid(record(m) && !('text' in m))
      const text = block.slice(end + 4, -2).replace(/(?<=^|\n)\\(\\*)(?=<!--argo-message:)/g, '$1')
      messages.push({ ...m, text } as MarkdownMessage)
    }
  }
  const result = { ...header, ...(header.kind === 'entry' ? { body } : { messages }) } as MarkdownDocument
  validate(result)
  return result
}

const documents = prefix + 'documents/'
const assets = prefix + 'assets/'
const address = (ref: DocumentRef) => sha256Hex(utf8(markdownPath(ref)))
const context = (vault: string, key: string, revision: number) =>
  ['argo-md/1', id(vault), key, revision].join('|')

// Store must be scoped to a single authenticated owner. No default provider,
// production route, or automatic upgrade from older formats.
export class MarkdownVault {
  private readonly store: ObjectStore
  private readonly dek: CryptoKey
  private readonly vault: string

  constructor(store: ObjectStore, dek: CryptoKey, vaultId: string) {
    this.store = store
    this.dek = dek
    this.vault = id(vaultId)
  }

  async upload(name: string, mime: string, data: Uint8Array): Promise<AssetRef> {
    const bytes = await encryptLLM1(this.dek, data)
    const digest = await sha256Hex(bytes)
    const asset = { name, mime, bytes: data.length, digest }
    validateAsset(asset)
    try {
      await this.store.put(assets + digest, bytes, { ifNoneMatch: '*' })
    } catch (error) {
      if (!(error instanceof PreconditionFailedError)) throw error
      await this.download(asset)
    }
    return asset
  }

  async download(asset: AssetRef): Promise<Uint8Array> {
    validateAsset(asset)
    const object = await this.store.get(assets + asset.digest)
    if (!object || await sha256Hex(object.bytes) !== asset.digest) throw new IntegrityError('Missing or corrupt asset')
    const data = await decryptLLM1(this.dek, object.bytes)
    if (data.length !== asset.bytes) throw new IntegrityError('Invalid asset length')
    return data
  }

  private async load(key: string): Promise<MarkdownVersion | null> {
    requireValid(hash.test(key))
    const stored = await this.store.get(documents + key)
    if (!stored) return null
    const wire = JSON.parse(fromUtf8(stored.bytes))
    requireValid(record(wire) && typeof wire.revision === 'number' && timestamp(wire.revision) &&
      wire.revision > 0 && isFieldEnvelope(wire.envelope))
    const { revision, envelope } = wire
    const text = await openField(this.dek, envelope, context(this.vault, key, revision))
    const document = text.startsWith('---\n') ? decodeMarkdown(text) : null
    const ref = document ?? JSON.parse(text)
    validateRef(ref)
    requireValid(document || ref?.format === 'argo-md/deleted/1')
    if (await address(ref) !== key) throw new IntegrityError('Wrong Markdown document')
    return { kind: ref.kind, id: ref.id, revision, etag: stored.etag, document }
  }

  async get(ref: DocumentRef): Promise<MarkdownVersion | null> {
    return this.load(await address(ref))
  }

  // No timestamp cursor. Read all heads so a second device can recover from
  // the object store alone. Reject a disappearing or regressing known head.
  async sync(previous: readonly MarkdownVersion[] = []): Promise<MarkdownVersion[]> {
    const known = new Map(previous.map(v => [markdownPath(v), v]))
    const result: MarkdownVersion[] = []
    for (const path of await this.store.list(documents)) {
      const head = await this.load(path.slice(documents.length))
      if (!head) throw new IntegrityError('Missing Markdown head')
      const name = markdownPath(head)
      const prior = known.get(name)
      if (prior && (head.revision < prior.revision ||
         (head.revision === prior.revision && head.etag !== prior.etag))) {
        throw new IntegrityError('Markdown head regressed or diverged')
      }
      known.delete(name)
      result.push(head)
    }
    if (known.size) throw new IntegrityError('Known Markdown head disappeared')
    return result
  }

  async save(document: MarkdownDocument, base?: MarkdownVersion): Promise<MarkdownVersion> {
    return this.publish(document, base)
  }

  async remove(base: MarkdownVersion): Promise<MarkdownVersion> {
    return this.publish(null, base)
  }

  private async publish(document: MarkdownDocument | null, base?: MarkdownVersion): Promise<MarkdownVersion> {
    const ref = document ?? base
    requireValid(ref)
    const { kind, id } = ref
    const text = document ? encodeMarkdown(document) : JSON.stringify({ format: 'argo-md/deleted/1', kind, id })
    const snapshot = document ? decodeMarkdown(text) : null
    const revision = (base?.revision ?? 0) + 1
    requireValid(timestamp(revision) && (!base || (base.document && base.kind === kind && base.id === id &&
      base.etag && base.revision > 0)))
    const key = await address({ kind, id })
    const path = documents + key
    if (base) {
      const current = await this.load(key)
      if (!current?.document || current.revision !== base.revision || current.etag !== base.etag)
        throw new PreconditionFailedError(path)
      requireValid(!snapshot || (snapshot.createdAtMs === current.document.createdAtMs &&
        snapshot.updatedAtMs >= current.document.updatedAtMs))
    }
    for (const asset of snapshot?.assets ?? []) await this.download(asset)
    const envelope = await sealField(this.dek, text, context(this.vault, key, revision))
    const bytes = utf8(JSON.stringify({ revision, envelope }))
    const { etag } = await this.store.put(path, bytes, base ? { ifMatch: base.etag } : { ifNoneMatch: '*' })
    return { kind, id, revision, etag, document: snapshot }
  }
}
