// A local projection, never a switch of the account's active backend.
// The caller must reconcile legacy media to verified Markdown assets first.
import { open } from './envelope.ts'
import { IntegrityError } from './errors.ts'
import { encodeMarkdown, type AssetRef, type MarkdownDocument, type MarkdownMessage } from './markdown.ts'
import { mediaRefs, openEntry, openFields } from './plaintext.ts'
import { isConversation, isEntry, isMessages, messagesBatchId, type VaultRecord } from './records.ts'
import type { VaultState } from './resolve.ts'

export async function projectMarkdown(
  key: CryptoKey,
  state: VaultState,
  id: string,
  verifiedAssets: ReadonlyMap<string, AssetRef>,
): Promise<MarkdownDocument> {
  const parent = state.latest.get(id)
  if (!parent || (!isEntry(parent) && !isConversation(parent))) throw new IntegrityError('Missing live document')
  const { createdAtMs, updatedAtMs } = parent
  const assets: AssetRef[] = []
  const media = new Map<string, string>()
  function collect(record: VaultRecord) {
    for (const { ref } of mediaRefs(record)) {
      if (media.has(ref)) continue
      const asset = verifiedAssets.get(ref)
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
    const messages: MarkdownMessage[] = []
    for (let batch = 0; batch < parent.batchCount; batch++) {
      const record = state.latest.get(messagesBatchId(id, batch))
      if (!record || !isMessages(record) || record.conversationId !== id || record.batch !== batch)
        throw new IntegrityError('Incomplete conversation')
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
      meta: { source, extra, media: Object.fromEntries(media) } }
  }
  encodeMarkdown(result)
  return result
}
