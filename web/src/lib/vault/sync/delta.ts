// From vault records to catalog rows, and from a stored object to its records.
//
// The catalog holds types, dates and object keys only. A row is derived from
// the record alone, so any unlocked client can rebuild the row of any revision
// from the vault, including for a revision another device wrote.

import {
  CHECKPOINT_PREFIX, fromUtf8, utf8, parseRecord, isFieldEnvelope, openField,
  FormatError,
  SEGMENT_PREFIX,
  isConversation,
  isEntry,
  isMessages,
  isTombstone,
  mediaRefs,
  openCheckpoint,
  openSegment,
  sha256Hex,
  type VaultRecord,
} from '@argo/vault'
import type { DeltaRow } from './catalogClient'

function ms(value: unknown): number {
  return typeof value === 'number' && Number.isSafeInteger(value) && value >= 0 ? value : 0
}

/** The catalog row of one record stored in `segmentKey`. */
export function deltaRow(record: VaultRecord, segmentKey: string): DeltaRow {
  if (isTombstone(record)) {
    return {
      itemId: record.id,
      itemType: record.itemType,
      createdAtMs: ms(record.deletedAtMs),
      updatedAtMs: ms(record.deletedAtMs),
      deleted: true,
      segmentKey,
      refs: [],
      flags: {},
    }
  }
  const refs = [...new Set(mediaRefs(record).map((r) => r.ref))]
  if (isEntry(record)) {
    const thumbnail = record.attachments.find((a) => a.thumbnailRef)?.thumbnailRef ?? null
    return {
      itemId: record.id,
      itemType: 'entry',
      entryType: record.entryType,
      createdAtMs: ms(record.createdAtMs),
      updatedAtMs: ms(record.updatedAtMs),
      deleted: false,
      segmentKey,
      refs,
      flags: thumbnail ? { thumbnailRef: thumbnail } : {},
    }
  }
  if (isConversation(record)) {
    return {
      itemId: record.id,
      itemType: 'conversation',
      createdAtMs: ms(record.createdAtMs),
      updatedAtMs: ms(record.updatedAtMs),
      deleted: false,
      segmentKey,
      refs,
      // The server refuses hosted model calls for a conversation kept on a local model.
      flags: record.localModelId !== null && record.localModelId !== undefined ? { localModel: true } : {},
    }
  }
  if (isMessages(record)) {
    const times = record.messages.map((m) => m.atMs)
    return {
      itemId: record.id,
      itemType: 'messages',
      parentId: record.conversationId,
      createdAtMs: ms(times.length > 0 ? Math.min(...times) : 0),
      updatedAtMs: ms(times.length > 0 ? Math.max(...times) : 0),
      deleted: false,
      segmentKey,
      refs,
      flags: {},
    }
  }
  const any = record as { conversationId?: unknown; createdAtMs?: unknown; updatedAtMs?: unknown }
  return {
    itemId: record.id,
    itemType: record.t,
    ...(typeof any.conversationId === 'string' ? { parentId: any.conversationId } : {}),
    createdAtMs: ms(any.createdAtMs),
    updatedAtMs: ms(any.updatedAtMs),
    deleted: false,
    segmentKey,
    refs,
    flags: {},
  }
}

/**
 * Open a segment or a checkpoint named by a catalog row and return its
 * records. The object is authenticated by its GCM tag, whose associated data
 * names the vault and (for a segment) the object key, so an object swapped in
 * storage does not open. When the caller knows the hash an authenticated
 * manifest recorded, it passes `expectedSha256` and a mismatch is refused.
 */
export async function openRecordObject(
  dek: CryptoKey,
  vaultId: string,
  key: string,
  bytes: Uint8Array,
  expectedSha256?: string,
): Promise<VaultRecord[]> {
  const sha256 = expectedSha256 ?? (await sha256Hex(bytes))
  if (key.startsWith('vault/items/')) {
    const parts = key.split('/')
    if (parts.length !== 5 || parts[4] !== await sha256Hex(bytes)) throw new FormatError('Item file changed')
    const envelope = JSON.parse(fromUtf8(bytes))
    if (!isFieldEnvelope(envelope)) throw new FormatError('Invalid sealed item')
    const row = parseRecord(JSON.parse(await openField(dek, envelope, ['item',vaultId,parts[2],parts[3]].join('|'))))
    if (parts[2] !== await sha256Hex(utf8(row.id)) || parts[3] !== String(row.rev)) throw new FormatError('Wrong item version')
    return [row]
  }
  if (key.startsWith(SEGMENT_PREFIX)) {
    return openSegment(dek, bytes, vaultId, {
      key,
      sha256,
      bytes: bytes.length,
      firstRevision: 1,
      lastRevision: Number.MAX_SAFE_INTEGER,
    })
  }
  if (key.startsWith(CHECKPOINT_PREFIX)) {
    const revision = Number(key.slice(CHECKPOINT_PREFIX.length, CHECKPOINT_PREFIX.length + 12))
    if (!Number.isSafeInteger(revision)) throw new FormatError(`Not a checkpoint key: ${key}`)
    return (await openCheckpoint(dek, bytes, vaultId, { revision, key, sha256 })).records
  }
  throw new FormatError(`Object ${key} does not hold records`)
}
