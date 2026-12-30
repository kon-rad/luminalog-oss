import { sealField } from './envelope.ts'
import type { ObjectStore } from './store.ts'
import { fromUtf8, sha256Hex, utf8 } from './bytes.ts'
import { MarkdownVault, encodeMarkdown, decodeMarkdown, markdownPath, type AssetRef, type MarkdownDocument } from './markdown.ts'
import { FormatError } from './errors.ts'

export interface ReadableSource {
  paths: string[]
  read(path: string): Promise<Uint8Array>
}

function check(ok: unknown): asserts ok {
  if (!ok) throw new FormatError('Inconsistent readable journal')
}

export async function readAsset(source: ReadableSource, asset: AssetRef) {
  const bytes = await source.read(markdownPath(asset))
  check(bytes.length === asset.bytes && await sha256Hex(bytes) === asset.digest)
  return bytes
}

// A readable export is user-supplied plaintext. Validation proves consistency,
// not authorship. Never follow a Markdown link or fetch a URL while importing.
export async function verifyReadable(source: ReadableSource, progress?: (message: string) => void) {
  const paths = new Set(source.paths)
  check(paths.size === source.paths.length && new Set(source.paths.map(p => p.toLowerCase())).size === paths.size)
  const partial = paths.has('PARTIAL.json')
  check(partial !== paths.has('COMPLETE.json') && partial === paths.has('missing-media.json'))
  const json = async (path: string) => JSON.parse(fromUtf8(await source.read(path)))
  const receipt = await json(partial ? 'PARTIAL.json' : 'COMPLETE.json')
  check(receipt.format === undefined || receipt.format === 'argo-md/1')
  const missing: string[] = partial ? await json('missing-media.json') : []
  check(Array.isArray(missing) && missing.every(r => typeof r === 'string' && /^(journals|voice)\//.test(r)))
  check(new Set(missing).size === missing.length && (!partial || missing.length > 0 &&
    missing.length === (receipt.missingLegacyMedia ?? receipt.counts.missingLegacyMedia)))
  if (receipt.revision != null) check(paths.has('records.json'))
  const sidecar = paths.has('records.json') ? await json('records.json') : {}
  if (receipt.revision != null) check(receipt.revision === sidecar.revision)
  const records: unknown[] = sidecar.records ?? []
  check(Array.isArray(records))
  const documents: MarkdownDocument[] = []
  const assets = new Map<string, AssetRef>()
  const ids = new Set<string>()
  const linked = new Set<string>()
  let messages = 0, entries = 0
  for (const path of paths) {
    if (['COMPLETE.json','PARTIAL.json','missing-media.json','records.json'].includes(path)) continue
    if (/^assets\/[0-9a-f]{64}$/.test(path)) continue
    check(/^(entries|conversations)\/[A-Za-z0-9_-]{1,128}\.md$/.test(path))
    const doc = decodeMarkdown(fromUtf8(await source.read(path)))
    check(markdownPath(doc) === path && !ids.has(doc.id))
    ids.add(doc.id)
    if (doc.kind === 'entry') {
      entries++
      const suffix = doc.meta?.generatedSuffix ?? ''
      check(typeof suffix === 'string' && doc.body.endsWith(suffix))
    } else messages += doc.messages.length
    for (const a of doc.assets) {
      check(paths.has(markdownPath(a)) && (!assets.has(a.digest) || assets.get(a.digest)?.bytes === a.bytes))
      assets.set(a.digest, a)
    }
    for (const [ref, digest] of Object.entries(doc.meta?.media ?? {})) {
      check(doc.assets.some(a => a.digest === digest))
      linked.add(ref)
    }
    documents.push(doc)
  }
  const counts = receipt.counts
  check(counts.entries === entries && counts.conversations === documents.length - entries &&
    counts.messages === messages && (counts.other === undefined || counts.other === records.length) &&
    (counts.media === assets.size || counts.media === linked.size) &&
    [...paths].filter(p => p.startsWith('assets/')).length === assets.size)
  let n = 0
  for (const asset of assets.values()) {
    progress?.('Checking media ' + (++n) + ' of ' + assets.size)
    await readAsset(source, asset)
  }
  return { documents, assets, missing, records, entries, conversations: documents.length - entries, messages }
}
export type ReadableJournal = Awaited<ReturnType<typeof verifyReadable>>

// A descriptor names plaintext on disk and ciphertext in an encrypted store.
// Change only protocol links and descriptor references, never arbitrary prose.
export function relinkAssets(doc: MarkdownDocument, replacements: ReadonlyMap<string, AssetRef>): MarkdownDocument {
  const digest = (old: string) => {
    const next = replacements.get(old)
    check(next)
    return next.digest
  }
  const rewrite = (text: string) => text.replace(/(\.\.\/assets\/)([a-f0-9]{64})(?=[)#?])/g,
    (_, prefix, old) => prefix + (replacements.has(old) ? digest(old) : old))
  const meta = { ...doc.meta }
  if (meta.media) meta.media = Object.fromEntries(Object.entries(meta.media).map(([ref, value]) => [ref, digest(String(value))]))
  if (typeof meta.generatedSuffix === 'string') meta.generatedSuffix = rewrite(meta.generatedSuffix)
  if (Array.isArray(meta.assetLinks)) meta.assetLinks = meta.assetLinks.map(link => rewrite(String(link)))
  const assets = doc.assets.map(a => ({ ...a, digest: digest(a.digest) }))
  return doc.kind === 'entry' ? { ...doc, meta, assets, body: rewrite(doc.body) } :
    { ...doc, meta, assets, messages: doc.messages.map(m => ({ ...m, text: rewrite(m.text) })) }
}

/** Import into a new, private provider namespace. Publish the namespace only after success. */
export async function importMarkdownFolder(source: ReadableSource, store: ObjectStore, key: CryptoKey, vaultId: string) {
  const journal = await verifyReadable(source)
  check(!(await store.list('vault/markdown/v1/')).length && journal.documents.length)
  const target = new MarkdownVault(store, key, vaultId)
  const replacements = new Map<string, AssetRef>()
  for (const asset of journal.assets.values()) {
    replacements.set(asset.digest, await target.upload(asset.name, asset.mime, await readAsset(source, asset)))
  }
  const hashes: Record<string,string> = {}
  for (const doc of journal.documents) {
    const next = relinkAssets(doc, replacements)
    await target.save(next)
    const saved = await target.get(next)
    check(saved?.document && encodeMarkdown(saved.document) === encodeMarkdown(next))
    hashes[markdownPath(next)] = await sha256Hex(utf8(encodeMarkdown(next)))
  }
  const sidecar = utf8(JSON.stringify({ records: journal.records, missingMedia: journal.missing }))
  const ref = await target.upload('records.json', 'application/json', sidecar)
  check(await sha256Hex(await target.download(ref)) === await sha256Hex(sidecar))
  check((await target.sync()).length === journal.documents.length)
  const index = await sealField(key, JSON.stringify({ ref, hashes }), 'argo-md/1:records:' + vaultId)
  await store.put('vault/markdown/v1/records', utf8(JSON.stringify(index)), { ifNoneMatch: '*' })
  return { entries: journal.entries, conversations: journal.conversations, messages: journal.messages,
    assets: journal.assets.size, omissions: journal.missing.length, records: journal.records.length }
}
