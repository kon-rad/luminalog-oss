import { markdownLink, type MarkdownDocument, type MarkdownVersion, type EntryRecord, seal } from '@argo/vault'
import { wordCount } from '@/lib/wordCount'
import type { CognitiveMapGeneration, JournalEntry } from '@/lib/firestore/models'
import type { CreateTextEntryInput } from './journals'
import { decodeEntryRecord } from './recordCodec'
import type { MarkdownRepository } from './markdown'

type Entry = Extract<MarkdownDocument, { kind: 'entry' }>
const events = new EventTarget()

function content(doc: Entry) {
  const suffix = doc.meta?.generatedSuffix ?? ''
  if (typeof suffix !== 'string' || !doc.body.endsWith(suffix)) throw new Error('Review changed Markdown links')
  return doc.body.slice(0, doc.body.length - suffix.length)
}

export class MarkdownEntries {
  constructor(private readonly uid: string, private readonly files: MarkdownRepository) {}

  private async model(doc: Entry): Promise<JournalEntry> {
    const source = doc.meta?.source as Partial<EntryRecord> | undefined
    const extra = doc.meta?.extra as Record<string, string> | undefined
    const key = this.files.key()
    const fields = Object.fromEntries(await Promise.all(Object.entries({ ...extra, title: doc.title, content: content(doc) })
      .map(async ([name, value]) => [name, await seal(key, value, 'journals.' + name)])))
    const prompts = await Promise.all(((doc.meta?.prompts ?? []) as string[]).map((p, i) =>
      seal(key, p, 'journals.prompts.items.' + i)))
    const entry = await decodeEntryRecord(this.uid, {
      entryType: 'text', attachments: [], excludeFromShare: false, ...source,
      id: doc.id, createdAtMs: doc.createdAtMs, updatedAtMs: doc.updatedAtMs,
      fields, prompts, wordCount: wordCount(content(doc)),
    } as EntryRecord, key)
    if (!entry) throw new Error('Unreadable Markdown entry')
    return entry
  }

  async list() {
    await this.files.resume()
    const heads = await this.files.refresh()
    const entries = await Promise.all(heads.flatMap(h => h.document?.kind === 'entry' ? [this.model(h.document)] : []))
    return entries.sort((a,b) => b.createdAt.getTime() - a.createdAt.getTime())
  }

  watch(onData: (rows: JournalEntry[]) => void, onError?: (error: unknown) => void) {
    let active = true
    let seq = 0
    const run = () => {
      const n = ++seq
      void this.list().then(rows => { if (active && seq === n) onData(rows) },
        err => { if (active && seq === n) onError?.(err) })
    }
    events.addEventListener('changed', run)
    const timer = setInterval(run, 30000)
    run()
    return () => { active = false; clearInterval(timer); events.removeEventListener('changed', run) }
  }

  private async commit(doc: Entry | null, base?: MarkdownVersion) {
    const id = await this.files.stage(doc, base)
    await this.files.retry(id)
    events.dispatchEvent(new Event('changed'))
  }

  async connections(id: string) {
    const entries = (await this.files.refresh()).flatMap(h => h.document?.kind === 'entry' ? [h.document] : [])
    const current = entries.find(e => e.id === id)
    if (!current) throw new Error('Missing entry')
    const linked = (entry: Entry, target: string) => {
      const source = entry.meta?.source as Partial<EntryRecord> | undefined
      return source?.links?.some(link => link.id === target) ||
        (entry.meta?.related as string[] | undefined)?.includes(target) ||
        entry.body.includes('](../entries/' + target + '.md)')
    }
    return {
      files: current.assets.map(a => ({ ref: a.digest, name: a.name, kind: 'asset' })),
      options: entries.filter(e => e.id !== id).map(e => ({
        id: e.id, title: e.title || new Date(e.createdAtMs).toLocaleString(),
        linked: linked(current, e.id) || linked(e, id),
      })),
    }
  }

  async download(id: string, digest: string) {
    const entry = (await this.files.reopen()).find(h => h.kind === 'entry' && h.id === id)
    const asset = entry?.document?.assets.find(a => a.digest === digest)
    if (!asset) throw new Error('Missing attachment')
    return this.files.download(asset)
  }

  async connect(id: string, targets: string[], files: File[]) {
    const heads = await this.files.reopen()
    const base = heads.find(h => h.kind === 'entry' && h.id === id)
    if (base?.document?.kind !== 'entry') throw new Error('Missing entry')
    const doc = structuredClone(base.document)
    const text = content(doc)
    const meta = doc.meta ??= {}
    const source = (meta.source ??= {}) as Partial<EntryRecord>
    const links = source.links ??= []
    const additions = []
    for (const target of new Set(targets)) {
      if (target === id || links.some(link => link.id === target)) continue
      if (!heads.some(h => h.kind === 'entry' && h.id === target && h.document)) throw new Error('Missing target')
      links.push({ id: target, rel: 'related' })
      additions.push(markdownLink({ kind: 'entry', id: target }, target))
    }
    const uploads = []
    for (const file of files) {
      const { asset, upload } = await this.files.attachment(file.name, file.type || 'application/octet-stream',
        new Uint8Array(await file.arrayBuffer()))
      const ref = 'assets/' + asset.digest
      const media = (meta.media ??= {}) as Record<string, string>
      media[ref] = asset.digest
      const kind = asset.mime.split('/')[0]
      const attachments = source.attachments ??= []
      attachments.push({ ref, role: 'original', kind: ['image', 'video', 'audio'].includes(kind) ? kind : 'document',
        cipher: 'LLM1', sha256: asset.digest, bytes: null, durationSec: null, width: null, height: null, thumbnailRef: null })
      doc.assets.push(asset)
      uploads.push(upload)
      additions.push(markdownLink(asset, asset.name))
    }
    if (!additions.length) return
    const suffix = (meta.generatedSuffix ?? '') + '\n\n' + additions.join('\n\n')
    meta.generatedSuffix = suffix
    doc.body = text + suffix
    doc.updatedAtMs = Math.max(Date.now(), doc.updatedAtMs)
    await this.files.retry(await this.files.stage(doc, base, uploads))
    events.dispatchEvent(new Event('changed'))
  }

  async create(input: CreateTextEntryInput, id: string = crypto.randomUUID()) {
    const createdAtMs = input.createdAt?.getTime() ?? Date.now()
    const known = (await this.files.reopen()).find(h => h.kind === 'entry' && h.id === id)
    if (known) await this.edit(id, { title: input.title, content: input.content })
    else await this.commit({ kind: 'entry', id, title: input.title, body: input.content, createdAtMs,
      updatedAtMs: Math.max(Date.now(), createdAtMs), assets: [], meta: {
        source: { t: 'entry', entryType: 'text', attachments: [], links: [], excludeFromShare: false },
        extra: input.promptText === undefined ? {} : { promptText: input.promptText },
      } })
    return id
  }

  async edit(id: string, patch: { title?: string; content?: string; exclude?: boolean;
    editedAt?: Date; fields?: string[]; map?: CognitiveMapGeneration } | null) {
    const base = (await this.files.reopen()).find(h => h.kind === 'entry' && h.id === id)
    if (base?.document?.kind !== 'entry') throw new Error('Open the entry before editing')
    if (!patch) return this.commit(null, base)
    const doc = structuredClone(base.document)
    doc.updatedAtMs = Math.max(Date.now(), doc.updatedAtMs)
    if (patch.title !== undefined) doc.title = patch.title
    content(doc)
    if (patch.content !== undefined) doc.body = patch.content + (doc.meta?.generatedSuffix ?? '')
    const meta = doc.meta ??= {}
    const source = (meta.source ??= {}) as Record<string, unknown>
    const fields = (source.meta ??= {}) as Record<string, unknown>
    if (patch.map) {
      const extra = (meta.extra ??= {}) as Record<string, unknown>
      extra['cognitiveMap.data'] = JSON.stringify(patch.map.map)
      fields.cognitiveMap = { generatedAtMs: patch.map.generatedAt.getTime(), model: patch.map.model, version: patch.map.version }
    }
    if (patch.editedAt) fields.contentEditedAtMs = patch.editedAt.getTime()
    if (patch.fields) fields.editHistory = [...((fields.editHistory ?? []) as unknown[]),
      { editedAtMs: doc.updatedAtMs, fields: patch.fields }]
    if (patch.exclude !== undefined) source.excludeFromShare = patch.exclude
    source.wordCount = wordCount(content(doc))
    await this.commit(doc, base)
  }
}
