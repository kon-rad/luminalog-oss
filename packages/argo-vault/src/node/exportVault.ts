// Plaintext export: markdown for entries and conversations, decrypted media,
// JSON for the remaining record types. Reads through an ObjectStore, writes to
// a local directory, and needs no network.

import { mkdir, writeFile } from 'node:fs/promises'
import { dirname, resolve, sep } from 'node:path'
import { sha256Hex } from '../bytes.ts'
import { decryptLLM1 } from '../media.ts'
import {
  allMediaRefs,
  conversationMessages,
  listConversations,
  listEntries,
  openEntry,
  openFields,
  openGeneric,
  openMessage,
} from '../plaintext.ts'
import { isGeneric, type Attachment } from '../records.ts'
import { liveRecords, tombstones } from '../resolve.ts'
import type { ObjectStore } from '../store.ts'
import type { VaultSnapshot } from '../vault.ts'

export interface ExportResult {
  entries: number
  conversations: number
  messages: number
  media: number
  otherRecords: number
  /** Paths written, relative to the output directory, sorted. */
  files: string[]
  problems: string[]
}

function safeName(id: string): string {
  const cleaned = id.replace(/[^A-Za-z0-9._-]/g, '_').replace(/^\.+/, '_')
  return cleaned.length > 0 ? cleaned.slice(0, 120) : '_'
}

function iso(ms: number): string {
  return new Date(ms).toISOString()
}

function attachmentLines(attachments: Attachment[], depth: string): string[] {
  return attachments.map((a) => {
    const details = [a.kind, a.role, a.durationSec != null ? `${a.durationSec} s` : null, a.width && a.height ? `${a.width}x${a.height}` : null]
      .filter(Boolean)
      .join(', ')
    const thumb = a.thumbnailRef ? ` (thumbnail: ${depth}media/${a.thumbnailRef})` : ''
    return `- ${details}: ${depth}media/${a.ref}${thumb}`
  })
}

export async function exportVault(
  store: ObjectStore,
  dek: CryptoKey,
  snapshot: VaultSnapshot,
  outDir: string,
): Promise<ExportResult> {
  const root = resolve(outDir)
  const result: ExportResult = { entries: 0, conversations: 0, messages: 0, media: 0, otherRecords: 0, files: [], problems: [] }
  const usedNames = new Set<string>()

  const write = async (relative: string, content: string | Uint8Array): Promise<void> => {
    const full = resolve(root, ...relative.split('/'))
    if (!full.startsWith(root + sep)) throw new Error(`Refusing to write outside the output directory: ${relative}`)
    await mkdir(dirname(full), { recursive: true })
    await writeFile(full, content)
    result.files.push(relative)
  }
  const unique = (relative: string): string => {
    let candidate = relative
    for (let n = 2; usedNames.has(candidate); n++) candidate = relative.replace(/(\.[a-z]+)$/, `-${n}$1`)
    usedNames.add(candidate)
    return candidate
  }

  const index: Record<string, unknown>[] = []

  for (const entry of listEntries(snapshot.state)) {
    const plain = await openEntry(dek, entry)
    const { title, content, ...rest } = plain.fields
    const lines = [
      `# ${title && title.trim() ? title : 'Untitled'}`,
      '',
      `- id: ${entry.id}`,
      `- type: ${entry.entryType}`,
      `- created: ${iso(entry.createdAtMs)}`,
      `- updated: ${iso(entry.updatedAtMs)}`,
    ]
    for (const link of entry.links) lines.push(`- ${link.rel}: ${link.id}`)
    lines.push('', content ?? '')
    for (const name of Object.keys(rest).sort()) lines.push('', `## ${name}`, '', rest[name]!)
    if (plain.prompts.length > 0) {
      lines.push('', '## Prompts', '')
      plain.prompts.forEach((p, i) => lines.push(`${i + 1}. ${p}`))
    }
    if (entry.attachments.length > 0) lines.push('', '## Attachments', '', ...attachmentLines(entry.attachments, '../'))
    const file = unique(`entries/${iso(entry.createdAtMs).slice(0, 10)}_${safeName(entry.id)}.md`)
    await write(file, lines.join('\n') + '\n')
    index.push({ t: 'entry', id: entry.id, file })
    result.entries++
  }

  for (const conversation of listConversations(snapshot.state)) {
    const fields = await openFields(dek, conversation.fields)
    const lines = [
      `# ${fields.title && fields.title.trim() ? fields.title : 'Conversation'}`,
      '',
      `- id: ${conversation.id}`,
      `- kind: ${conversation.kind}`,
      `- created: ${iso(conversation.createdAtMs)}`,
      `- updated: ${iso(conversation.updatedAtMs)}`,
    ]
    for (const session of conversation.sessions) {
      const recording = session.recording ? `, recording: ../media/${session.recording.ref}` : ''
      lines.push(`- session ${session.sessionId} (${session.mode}, started ${iso(session.startedAtMs)}${recording})`)
    }
    lines.push('', '## Messages', '')
    for (const message of conversationMessages(snapshot.state, conversation.id)) {
      const plain = await openMessage(dek, message)
      const who = plain.agentId ? `${plain.author} (${plain.agentId})` : plain.author
      const mode = plain.inputMode ? `, ${plain.inputMode}` : ''
      lines.push(`**${who}** (${iso(plain.atMs)}${mode}):`, '', plain.text, '')
      for (const source of plain.sources) {
        lines.push(`- source ${source.journalId}${source.title ? `: ${source.title}` : ''}${source.snippet ? ` | ${source.snippet}` : ''}`)
      }
      if (plain.sources.length > 0) lines.push('')
      lines.push(...attachmentLines(message.attachments, '../'))
      result.messages++
    }
    if (fields.rawTranscript) lines.push('## Raw transcript', '', fields.rawTranscript, '')
    const file = unique(`conversations/${iso(conversation.createdAtMs).slice(0, 10)}_${safeName(conversation.id)}.md`)
    await write(file, lines.join('\n'))
    index.push({ t: 'conversation', id: conversation.id, file })
    result.conversations++
  }

  for (const record of liveRecords(snapshot.state)) {
    if (!isGeneric(record)) continue
    const plain = await openGeneric(dek, record)
    const file = unique(`records/${record.t}/${safeName(record.id)}.json`)
    await write(
      file,
      JSON.stringify(
        {
          t: record.t,
          id: record.id,
          kind: record.kind ?? null,
          createdAtMs: record.createdAtMs,
          updatedAtMs: record.updatedAtMs,
          fields: plain.fields,
          lists: plain.lists,
          meta: record.meta,
        },
        null,
        2,
      ) + '\n',
    )
    index.push({ t: record.t, id: record.id, file })
    result.otherRecords++
  }

  for (const media of allMediaRefs(snapshot.state)) {
    const object = await store.get(media.ref)
    if (!object) {
      result.problems.push(`Missing media object ${media.ref}`)
      continue
    }
    if (media.sha256 !== null && (await sha256Hex(object.bytes)) !== media.sha256) {
      result.problems.push(`Media object ${media.ref} does not match its recorded SHA-256; not exported`)
      continue
    }
    try {
      await write(`media/${media.ref}`, await decryptLLM1(dek, object.bytes))
      result.media++
    } catch (err) {
      result.problems.push(`Media object ${media.ref}: ${err instanceof Error ? err.message : String(err)}`)
    }
  }

  await write(
    'index.json',
    JSON.stringify(
      {
        format: 'argo-vault-export',
        vaultId: snapshot.header.vaultId,
        revision: snapshot.revision,
        items: index,
        deleted: tombstones(snapshot.state).map((t) => ({ id: t.id, itemType: t.itemType, deletedAtMs: t.deletedAtMs })),
      },
      null,
      2,
    ) + '\n',
  )
  result.files.sort()
  return result
}
