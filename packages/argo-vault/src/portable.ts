import { unpackDocument } from './documentFile.ts'
import { fromUtf8, sha256Hex, utf8 } from './bytes.ts'
import { open, openField, sealField, type SealedField } from './envelope.ts'
import { IntegrityError } from './errors.ts'
import { decryptLLM1 } from './media.ts'
import { encodeMarkdown, markdownLink, markdownPath, MarkdownVault, type AssetRef, type MarkdownDocument } from './markdown.ts'
import { projectMarkdown } from './markdownProjection.ts'
import { mediaRefs, openGeneric } from './plaintext.ts'
import { isEntry, isConversation, isGeneric, isMessages, messagesBatchId, type EntryRecord } from './records.ts'
import { liveRecords, tombstones } from './resolve.ts'
import type { ObjectStore } from './store.ts'
import type { VaultSnapshot } from './vault.ts'

export function entryGraph(entries: Pick<EntryRecord, 'id' | 'links'>[]) {
  const graph = new Map(entries.map(e => [e.id, new Set<string>()]))
  for (const e of entries) for (const link of e.links) {
    if (e.id === link.id || !graph.has(link.id)) continue
    graph.get(e.id)!.add(link.id)
    graph.get(link.id)!.add(e.id)
  }
  return graph
}

const types: Record<string, string> = {
  jpg: 'image/jpeg', jpeg: 'image/jpeg', png: 'image/png', heic: 'image/heic',
  webp: 'image/webp', m4a: 'audio/mp4', mp3: 'audio/mpeg', wav: 'audio/wav',
  mp4: 'video/mp4', mov: 'video/quicktime', pdf: 'application/pdf',
}

export interface PortableSink {
  asset(name: string, mime: string, bytes: Uint8Array): Promise<AssetRef>
  document(doc: MarkdownDocument): Promise<void>
  records(json: string): Promise<void>
}

export async function convertSnapshot(store: ObjectStore, key: CryptoKey, snapshot: VaultSnapshot, sink: PortableSink, account?: Record<string, unknown>, omissions?: Set<string>) {
  if (snapshot.readOnly) throw new IntegrityError('Unsupported source format')
  const records = [...liveRecords(snapshot.state)]
  const entries = records.filter(isEntry)
  const conversations = records.filter(isConversation)
  const graph = entryGraph(entries)
  const refs = new Map<string, ReturnType<typeof mediaRefs>[number]>()
  const documents = new Set<string>()
  const info = new Map<string, { name: string; mime: string }>()
  const others = []
  let messages = 0
  for (const record of records) {
    if (isMessages(record)) {
      const parent = snapshot.state.latest.get(record.conversationId)
      if (!parent || !isConversation(parent) || record.batch < 0 || record.batch >= parent.batchCount ||
          messagesBatchId(parent.id, record.batch) !== record.id) throw new IntegrityError('Orphan message batch')
      messages += record.messages.length
    }
    if (isEntry(record)) {
      const files = record.meta?.files as Record<string, {name:SealedField; mime:string}> | undefined
      for (const a of record.attachments) {
        if (a.kind === 'document') documents.add(a.ref)
        const file = files?.[a.ref]
        if (file) info.set(a.ref, { name: await open(key, file.name), mime: file.mime })
      }
    }
    for (const m of mediaRefs(record)) {
      const old = refs.get(m.ref)
      if ((old?.sha256 && m.sha256 && old.sha256 !== m.sha256) ||
          (old?.bytes != null && m.bytes != null && old.bytes !== m.bytes)) throw new IntegrityError('Conflicting media descriptors')
      refs.set(m.ref, { ...m, sha256: m.sha256 ?? old?.sha256 ?? null, bytes: m.bytes ?? old?.bytes ?? null })
    }
    if (!isEntry(record) && !isConversation(record) && !isMessages(record))
      others.push(isGeneric(record) ? { ...record, ...await openGeneric(key, record) } : record)
  }
  const missing = new Set<string>()
  const assets = new Map<string, AssetRef>()
  for (const [ref, m] of refs) {
    const stored = await store.get(ref)
    // The signed store returns null only for an object GET 404. Never mask
    // transport, authorization, digest or decryption errors.
    if (!stored && omissions && /^(journals|voice)\//.test(ref)) {
      missing.add(ref)
      omissions.add(ref)
      continue
    }
    if (!stored || (m.bytes !== null && stored.bytes.length !== m.bytes) ||
        (m.sha256 && await sha256Hex(stored.bytes) !== m.sha256)) throw new IntegrityError('Missing or changed media')
    const bytes = await decryptLLM1(key, stored.bytes)
    const doc = documents.has(ref) ? unpackDocument(bytes) : undefined
    const name = doc?.name ?? info.get(ref)?.name ?? ref.split('/').pop()!
    const mime = info.get(ref)?.mime ?? types[name.split('.').pop()!.toLowerCase()] ?? 'application/octet-stream'
    assets.set(ref, await sink.asset(name, mime, doc?.data ?? bytes))
  }
  const paths = new Set<string>()
  for (const r of [...entries, ...conversations]) {
    const d = await projectMarkdown(key, snapshot.state, r.id, assets, missing)
    const path = markdownPath(d).toLowerCase()
    if (paths.has(path)) throw new IntegrityError('Ambiguous filename')
    paths.add(path)
    if (d.kind === 'entry') {
      const related = [...graph.get(d.id)!].sort()
      const links = related.map(id => markdownLink({ kind: 'entry', id }, id))
      const files = d.assets.map(a => markdownLink(a, a.name))
      const suffix = (links.length ? '\n\n## Linked entries\n\n' + links.join('\n\n') : '') +
        (files.length ? '\n\n## Attachments\n\n' + files.join('\n\n') : '')
      d.meta = { ...d.meta, related, generatedSuffix: suffix }
      d.body += suffix
    }
    await sink.document(d)
  }
  const counts = { entries: entries.length, conversations: conversations.length, messages, media: assets.size, other: others.length }
  await sink.records(JSON.stringify({ revision: snapshot.revision, counts, account, ...(missing.size ? { missingMedia: [...missing] } : {}), records: others,
    deleted: [...tombstones(snapshot.state)], sourceRecords: [...snapshot.state.latest.values()] }))
  return counts
}

export function plaintextSink(write: (path: string, data: Uint8Array) => Promise<void>): PortableSink {
  const seen = new Set<string>()
  return {
    async asset(name, mime, data) {
      const a = { name, mime, bytes: data.length, digest: await sha256Hex(data) }
      if (!seen.has(a.digest)) await write(markdownPath(a), data)
      seen.add(a.digest)
      return a
    },
    async document(d) { await write(markdownPath(d), utf8(encodeMarkdown(d))) },
    async records(json) { await write('records.json', utf8(json)) },
  }
}

export async function stageMarkdown(source: ObjectStore, key: CryptoKey, snapshot: VaultSnapshot, target: ObjectStore, account?: Record<string, unknown>, omissions?: Set<string>) {
  const vault = new MarkdownVault(target, key, snapshot.header.vaultId)
  if ((await vault.sync()).length) throw new IntegrityError('Use an empty destination')
  const hashes: Record<string, string> = {}
  const counts = await convertSnapshot(source, key, snapshot, {
    asset: (name, mime, data) => vault.upload(name, mime, data),
    async document(d) {
      hashes[markdownPath(d)] = await sha256Hex(utf8(encodeMarkdown(d)))
      await vault.save(d)
      const saved = await vault.get(d)
      if (!saved?.document || encodeMarkdown(saved.document) !== encodeMarkdown(d)) throw new IntegrityError('Document mismatch')
    },
    async records(json) {
      const ref = await vault.upload('records.json', 'application/json', utf8(json))
      if (await sha256Hex(await vault.download(ref)) !== await sha256Hex(utf8(json))) throw new IntegrityError('Record mismatch')
      await target.put('vault/markdown/v1/records', utf8(JSON.stringify(await sealField(key, JSON.stringify({ ref, hashes }), 'argo-md/1:records:' + snapshot.header.vaultId))), { ifNoneMatch: '*' })
    },
  }, account, omissions)
  if ((await vault.sync()).length !== counts.entries + counts.conversations) throw new IntegrityError('Count mismatch')
  return counts
}

/** Restore an immutable staging snapshot. Refuse partial, edited or mixed generations. */
export async function restoreMarkdown(store: ObjectStore, key: CryptoKey, vaultId: string,
  write: (path: string, data: Uint8Array) => Promise<void>) {
  const vault = new MarkdownVault(store, key, vaultId)
  const index = await store.get('vault/markdown/v1/records')
  if (!index) throw new IntegrityError('Missing record index')
  const { ref, hashes } = JSON.parse(await openField(key, JSON.parse(fromUtf8(index.bytes)), 'argo-md/1:records:' + vaultId))
  const records = await vault.download(ref)
  const remaining = new Map(Object.entries(hashes))
  const assets = new Set<string>()
  for (const { document: d } of await vault.sync()) {
    if (!d) throw new IntegrityError('Unexpected deleted document')
    const path = markdownPath(d)
    const bytes = utf8(encodeMarkdown(d))
    if (remaining.get(path) !== await sha256Hex(bytes)) throw new IntegrityError('Unexpected document')
    remaining.delete(path)
    for (const a of d.assets) {
      if (!assets.has(a.digest)) await write(markdownPath(a), await vault.download(a))
      assets.add(a.digest)
    }
    await write(path, bytes)
  }
  if (remaining.size) throw new IntegrityError('Missing documents')
  await write('records.json', records)
}
