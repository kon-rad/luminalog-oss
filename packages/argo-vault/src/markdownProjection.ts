// A local projection, never a switch of the account's active backend.
// The caller must reconcile legacy media to verified Markdown assets first.
import { open } from './envelope.ts'
import { IntegrityError } from './errors.ts'
import { encodeMarkdown, markdownLink, type AssetRef, type MarkdownDocument, type MarkdownMessage } from './markdown.ts'
import { mediaRefs, openEntry, openFields } from './plaintext.ts'
import { isConversation, isEntry, isMessages, messagesBatchId, type VaultRecord } from './records.ts'
import type { VaultState } from './resolve.ts'

export async function projectMarkdown(
  key: CryptoKey,
  state: VaultState,
  id: string,
  verifiedAssets: ReadonlyMap<string, AssetRef>,
  missingLegacy: ReadonlySet<string> = new Set(),
): Promise<MarkdownDocument> {
  const parent = state.latest.get(id)
  if (!parent || (!isEntry(parent) && !isConversation(parent))) throw new IntegrityError('Missing live document')
  const { createdAtMs, updatedAtMs } = parent
  const assets: AssetRef[] = []
  const missing = new Set<string>()
  const media = new Map<string, string>()
  function collect(record: VaultRecord) {
    for (const { ref } of mediaRefs(record)) {
      if (media.has(ref)) continue
      const asset = verifiedAssets.get(ref)
      if (!asset && missingLegacy.has(ref) && /^(journals|voice)\//.test(ref)) {
        missing.add(ref)
        continue
      }
      if (!asset) throw new IntegrityError('Unresolved source media')
      media.set(ref, asset.digest)
      assets.push(asset)
    }
  }
  collect(parent)
  let result: MarkdownDocument
  if (isEntry(parent)) {
    const { fields, prompts } = await openEntry(key, parent)
    const { title = '', content = '', ...extra } = fields
    const { fields: _fields, prompts: _prompts, ...source } = parent
    result = { kind: 'entry', id, createdAtMs, updatedAtMs, title, body: content, assets,
      meta: { source, extra, prompts, media: Object.fromEntries(media) } }
  } else {
    const { title = '', ...extra } = await openFields(key, parent.fields)
    const { fields: _fields, ...source } = parent
    if (parent.id !== id || !Number.isSafeInteger(parent.batchCount) || parent.batchCount < 0 ||
        parent.batchCount > state.latest.size) throw new IntegrityError('Incomplete conversation')
    const batches = []
    const messages: MarkdownMessage[] = []
    for (let batch = 0; batch < parent.batchCount; batch++) {
      const record = state.latest.get(messagesBatchId(id, batch))
      if (!record || !isMessages(record) || record.id !== messagesBatchId(id, batch) || record.conversationId !== id || record.batch !== batch)
        throw new IntegrityError('Incomplete conversation')
      // Preserve batch boundaries, revisions and extensions for recovery without
      // storing a second copy of the transcript or any legacy field ciphertext.
      const { messages: rows, ...fields } = record
      batches.push({ fields, count: rows.length })
      collect(record)
      for (const { id: messageId, author, atMs, text, ...meta } of record.messages) {
        const sources = await Promise.all(meta.sources.map(async s => ({
          ...s, title: s.title && await open(key, s.title), snippet: s.snippet && await open(key, s.snippet),
        })))
        messages.push({ id: messageId, author, atMs, text: await open(key, text), meta: {
          ...meta, sources,
          modelUsage: meta.modelUsage && await open(key, meta.modelUsage),
          promptDetails: meta.promptDetails && await open(key, meta.promptDetails),
        } })
      }
    }
    result = { kind: 'conversation', id, createdAtMs, updatedAtMs, title, assets, messages,
      meta: { source, extra, batches, media: Object.fromEntries(media), assetLinks: assets.map(a => markdownLink(a, a.name)) } }
  }
  if (missing.size) result.meta = { ...result.meta, missingMedia: [...missing] }
  encodeMarkdown(result)
  return result
}
