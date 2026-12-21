// Memories (user facts) on a vault account. The catalog has no listing route for this type, so the list comes from the
// resolved vault head the sync engine already holds.

import { isGeneric, type GenericRecord, type VaultRecord } from '@argo/vault'
import { openGenericSafe } from './recordCodec'
import type { VaultSession } from './session'

import { factMetadata, type ProfileFact } from '@/lib/ai/aboutMe'

export interface VaultMemory extends ProfileFact {
  status: string
}

async function decodeMemory(session: VaultSession, record: GenericRecord): Promise<VaultMemory> {
  const fields = await openGenericSafe(session.dek(), record)
  const userAuthored = record.meta?.userAuthored === true
  let importance: number | null = userAuthored ? 8 : 5
  if (record.fields.meta) {
    try {
      const parsed = JSON.parse(fields.meta ?? '') as { importance?: unknown }
      importance = typeof parsed.importance === 'number' ? parsed.importance : null
    } catch {
      importance = null
    }
  }
  return {
    id: record.id,
    status: typeof record.meta?.status === 'string' ? record.meta.status : '',
    userAuthored,
    ...factMetadata({ ...record.meta, category: fields.category }),
    subject: fields.subject ?? '',
    statement: fields.statement ?? '',
    importance,
  }
}

/** Every memory with the given status (default `active`). */
export async function listMemories(session: VaultSession, status = 'active'): Promise<VaultMemory[]> {
  const records = (await session.reader.listType('memory')).filter(
    (r): r is GenericRecord => isGeneric(r as VaultRecord) && (r as GenericRecord).meta?.status === status,
  )
  return Promise.all(records.map((record) => session.decode(record, () => decodeMemory(session, record))))
}
