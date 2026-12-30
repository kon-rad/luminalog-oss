import { openDB } from 'idb'
import {
  MarkdownVault, decryptLLM1, encodeMarkdown, fromBase64, markdownPath, sealField, sha256Hex, toBase64, utf8,
  type AssetRef, type MarkdownDocument, type MarkdownVersion, type ObjectStore,
} from '@argo/vault'
import type { VaultAccount } from '../sync/catalogClient'

const root = 'vault/markdown/v1/'
const docs = root + 'documents/'
type Wire = { bytes: string; etag: string }
type Put = { binary?: Uint8Array; key: string; bytes: string; ifNoneMatch?: '*'; ifMatch?: string; baseRevision?: number;
  assets?: string[]; deleted?: boolean }
type Post = (body: unknown) => Promise<unknown>
type Pending = { uploads: Put[]; head: Put; conflict?: boolean }

export class MarkdownConflict extends Error {
  constructor(readonly operation: IDBValidKey, readonly draft: MarkdownVersion, readonly current?: MarkdownVersion) {
    super('Markdown conflict. The draft was retained for review.')
  }
}

function check(ok: unknown): asserts ok {
  if (!ok) throw new Error('Invalid Markdown vault state')
}

// A separate database per authenticated binding. Only encrypted wire objects
// and opaque conditional-write metadata survive sign-out.
export class MarkdownRepository {
  private readonly db
  private readonly binding
  constructor(uid: string, account: VaultAccount, private readonly unlocked: () => CryptoKey,
    private readonly post: Post) {
    check(uid && account.documentFormat === 'argo-md/1' && account.storageKind === 'argo_s3' &&
      !account.fileMode && !account.writesPaused && account.storageGeneration > 0 && account.vaultId)
    this.binding = { format: 'argo-md/1', vaultId: account.vaultId, storageGeneration: account.storageGeneration }
    this.db = openDB('argo-md:' + JSON.stringify([uid, this.binding]), 1, { upgrade(db) {
      db.createObjectStore('pending')
      db.createObjectStore('cache')
    } })
  }

  key() { return this.unlocked() }

  private async request(body: object) {
    this.unlocked()
    const reply = await this.post({ ...body, ...this.binding })
    this.unlocked()
    check(reply && typeof reply === 'object')
    return reply as Partial<Wire> & { keys?: string[]; url?: string; etags?: Record<string,string>; available?: string[] }
  }

  private reader(objects: Map<string, Wire>) {
    const store: ObjectStore = {
      list: async prefix => [...objects.keys()].filter(k => k.startsWith(prefix)),
      get: async key => {
        const value = objects.get(key)
        return value ? { bytes: fromBase64(value.bytes), etag: value.etag } : null
      },
      put: async () => { throw new Error('Read only') },
    }
    return new MarkdownVault(store, this.unlocked(), this.binding.vaultId)
  }

  async reopen() {
    return this.reader(await (await this.db).get('cache', 'heads') ?? new Map()).sync()
  }

  async refresh() {
    const { keys, etags, available } = await this.request({ op: 'list' })
    const inventory = available && new Set(available)
    const cache = await (await this.db).get('cache', 'heads') as Map<string, Wire> | undefined
    check(Array.isArray(keys) && new Set(keys).size === keys.length)
    const objects = new Map<string, Wire>()
    for (const key of keys) {
      check(key.startsWith(docs) && /^[a-f0-9]{64}$/.test(key.slice(docs.length)))
      const held = cache?.get(key)
      objects.set(key, held && held.etag === etags?.[key] ? held : await this.fetch(key))
    }
    const heads = await this.reader(objects).sync(await this.reopen())
    for (const head of heads) for (const asset of head.document?.assets ?? []) {
      if (inventory) check(inventory.has(asset.digest))
      else await this.download(asset)
    }
    // Compare once more under the write lock to avoid a slower tab rolling back a newer scan.
    const db = await this.db
    const prior = await db.get('cache', 'heads') as Map<string, Wire> | undefined
    if (prior) {
      const old = await this.reader(prior).sync()
      await this.reader(objects).sync(old)
      for (const deleted of old.filter(h => !h.document)) {
        check(heads.some(h => h.id === deleted.id && h.kind === deleted.kind && h.revision === deleted.revision))
      }
    }
    const tx = db.transaction('cache', 'readwrite')
    const latest = await tx.store.get('heads') as Map<string, Wire> | undefined
    check(latest?.size === prior?.size && (!prior || [...prior].every(([k,v]) => latest?.get(k)?.etag === v.etag)))
    await tx.store.put(objects, 'heads')
    await tx.done
    return heads
  }

  private async fetch(key: string): Promise<Wire> {
    const { bytes, etag } = await this.request({ op: 'get', key })
    check(typeof bytes === 'string' && typeof etag === 'string' && etag)
    return { bytes, etag }
  }

  private async transfer(digest: string, binary?: Uint8Array) {
    const { url } = await this.request(binary ? { op: 'assetWrite', digest, length: binary.length } : { op: 'assetRead', digest })
    check(url && new URL(url).protocol === 'https:')
    const response = await fetch(url, { credentials: 'omit', redirect: 'error', cache: 'no-store',
      ...(binary ? { method: 'PUT', body: binary as Uint8Array<ArrayBuffer>, headers: { 'If-None-Match': '*' } } : {}) })
    this.unlocked()
    check(response.ok || (binary && response.status === 412))
    return response
  }

  async download(asset: AssetRef) {
    if (asset.bytes >= 6 * 1024 * 1024) {
      const bytes = new Uint8Array(await (await this.transfer(asset.digest)).arrayBuffer())
      check(await sha256Hex(bytes) === asset.digest)
      const plain = await decryptLLM1(this.unlocked(), bytes)
      check(plain.length === asset.bytes)
      return plain
    }
    const path = root + 'assets/' + asset.digest
    return this.reader(new Map([[path, await this.fetch(path)]])).download(asset)
  }

  async attachment(name: string, mime: string, data: Uint8Array) {
    let upload!: Put
    const writer = new MarkdownVault({
      list: async () => [], get: async () => null,
      put: async (key, bytes) => {
        check(bytes.length <= 1024 ** 3)
        upload = data.length >= 6 * 1024 * 1024 ? { key, bytes: '', binary: bytes, ifNoneMatch: '*' } :
          { key, bytes: toBase64(bytes), ifNoneMatch: '*' }
        return { etag: '' }
      },
    }, this.unlocked(), this.binding.vaultId)
    return { asset: await writer.upload(name, mime, data), upload }
  }

  // Null is an explicit delete. Callers edit a copy of the decoded document,
  // including its extension fields. Conversation writers share the same queue.
  async stage(document: MarkdownDocument | null, base?: MarkdownVersion, uploads: Put[] = []) {
    const ref = document ?? base
    check(ref)
    const address = await sha256Hex(utf8(markdownPath(ref)))
    const revision = (base?.revision ?? 0) + 1
    check(Number.isSafeInteger(revision))
    if (base) {
      const known = (await this.reopen()).find(h => h.kind === ref.kind && h.id === ref.id)
      check(known?.document && known.etag === base.etag && known.revision === base.revision &&
        base.id === ref.id && base.kind === ref.kind && (!document ||
        (document.createdAtMs === known.document.createdAtMs && document.updatedAtMs >= known.document.updatedAtMs)))
    }
    const text = document ? encodeMarkdown(document) :
      JSON.stringify({ format: 'argo-md/deleted/1', kind: ref.kind, id: ref.id })
    const assets = document?.assets.map(a => a.digest) ?? []
    check(assets.length <= 128 && uploads.every(u => assets.some(d => u.key === root + 'assets/' + d)))
    const envelope = await sealField(this.unlocked(), text, ['argo-md/1', this.binding.vaultId, address, revision].join('|'))
    const bytes = utf8(JSON.stringify({ revision, envelope }))
    check(bytes.length <= 7 * 1024 * 1024)
    const head: Put = { key: docs + address, bytes: toBase64(bytes), deleted: !document, assets,
      ...(base ? { ifMatch: base.etag, baseRevision: base.revision } : { ifNoneMatch: '*' }) }
    const id = crypto.randomUUID()
    await (await this.db).add('pending', { uploads, head }, id)
    return id
  }

  async pending() { return (await this.db).getAllKeys('pending') }

  async draft(id: IDBValidKey) {
    const row: Pending = await (await this.db).get('pending', id)
    check(row)
    const [head] = await this.reader(new Map([[row.head.key, { bytes: row.head.bytes, etag: 'pending' }]])).sync()
    check(head)
    return head
  }

  // Explicit resolution only. Do not drop the original before the replacement
  // has been authenticated and acknowledged, including after a failed retry.
  async resolve(conflict: MarkdownConflict, replacement: MarkdownDocument | null) {
    check(conflict.current?.document && conflict.draft.id === conflict.current.id &&
      conflict.draft.kind === conflict.current.kind)
    const db = await this.db
    const row: Pending = await db.get('pending', conflict.operation)
    check(row?.conflict)
    const uploads = row.uploads.filter(u => replacement?.assets.some(a => u.key === root + 'assets/' + a.digest))
    const saved = await this.retry(await this.stage(replacement, conflict.current, uploads))
    await db.delete('pending', conflict.operation)
    return saved
  }

  async resume() {
    const conflicts: MarkdownConflict[] = []
    for (const id of await this.pending()) {
      try { await this.retry(id) }
      catch (error) {
        if (error instanceof MarkdownConflict) conflicts.push(error)
        else if (await (await this.db).get('pending', id)) throw error
      }
    }
    return conflicts
  }

  async retry(id: IDBValidKey) {
    const db = await this.db
    const row: Pending = await db.get('pending', id)
    const draft = await this.draft(id)
    if (row.conflict) {
      const current = (await this.reopen()).find(h => h.kind === draft.kind && h.id === draft.id)
      throw new MarkdownConflict(id, draft, current)
    }
    for (const put of row.uploads) {
      const digest = await sha256Hex(put.binary ?? fromBase64(put.bytes))
      check(put.key === root + 'assets/' + digest && draft.document?.assets.some(a => a.digest === digest))
      if (put.binary) await this.transfer(digest, put.binary)
      else await this.request({ op: 'put', key: put.key, bytes: put.bytes, ifNoneMatch: '*' })
    }
    for (const asset of draft.document?.assets ?? []) await this.download(asset)
    let result
    try {
      result = await this.request({ op: 'put', ...row.head })
    } catch (error) {
      const refusal = error as { status?: number; code?: string }
      if (refusal.status !== 412 && !(refusal.status === 409 && refusal.code === 'markdown_conflict')) throw error
      await db.put('pending', { ...row, conflict: true }, id)
      const current = (await this.refresh()).find(h => h.kind === draft.kind && h.id === draft.id)
      throw new MarkdownConflict(id, draft, current)
    }
    check(result.etag)
    const heads = await this.refresh()
    const saved = heads.find(h => h.kind === draft.kind && h.id === draft.id)
    if (!saved || saved.revision !== draft.revision || saved.etag !== result.etag) {
      await db.put('pending', { ...row, conflict: true }, id)
      throw new MarkdownConflict(id, draft, saved)
    }
    const cache: Map<string, Wire> = await db.get('cache', 'heads')
    check(cache.get(row.head.key)?.bytes === row.head.bytes)
    await db.delete('pending', id)
    return saved
  }
}
