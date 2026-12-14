// Resolution: from an ordered stream of records to the latest record per item.
//
// Records are applied in order: checkpoint first, then each listed segment in
// manifest order, records in array order. Rules:
//   1. A record with a lower rev than the one held for its id is ignored.
//   2. Otherwise a later record supersedes the earlier one for the same id.
//   3. While the held record is a tombstone, only another tombstone, or a record
//      with a higher rev that carries "undelete": true, is accepted. Anything
//      else is ignored. A deletion is never resurrected silently.
//   4. A record may not change the type of an existing item.
//   5. Records that name a conversationId (message batches, chunk maps) are not
//      live while that conversation is tombstoned.

import { FormatError } from './errors.ts'
import { isTombstone, type TombstoneRecord, type VaultRecord } from './records.ts'

export interface IgnoredRecord {
  id: string
  rev: number
  t: string
  reason: 'stale' | 'tombstoned'
}

export interface VaultState {
  /** Latest accepted record per item id, tombstones included. Insertion order is not significant. */
  latest: Map<string, VaultRecord>
  ignored: IgnoredRecord[]
}

export function emptyState(): VaultState {
  return { latest: new Map(), ignored: [] }
}

export function cloneState(state: VaultState): VaultState {
  return { latest: new Map(state.latest), ignored: [...state.ignored] }
}

/** Why `record` would be refused on top of `state`, or null when it would be accepted. */
export function refusalReason(state: VaultState, record: VaultRecord): IgnoredRecord['reason'] | null {
  const held = state.latest.get(record.id)
  if (!held) return null
  if (record.rev < held.rev) return 'stale'
  if (isTombstone(held)) {
    if (isTombstone(record)) return null
    if (record.undelete === true && record.rev > held.rev) return null
    return 'tombstoned'
  }
  return null
}

export function applyRecords(state: VaultState, records: readonly VaultRecord[]): VaultState {
  for (const record of records) {
    const reason = refusalReason(state, record)
    if (reason) {
      state.ignored.push({ id: record.id, rev: record.rev, t: record.t, reason })
      continue
    }
    const held = state.latest.get(record.id)
    if (held) {
      const heldType = isTombstone(held) ? held.itemType : held.t
      const newType = isTombstone(record) ? record.itemType : record.t
      if (heldType !== newType) {
        throw new FormatError(`Record ${record.id}: type changes from ${heldType} to ${newType}`)
      }
    }
    state.latest.set(record.id, record)
  }
  return state
}

function conversationIdOf(record: VaultRecord): string | null {
  const value = (record as { conversationId?: unknown }).conversationId
  return typeof value === 'string' ? value : null
}

/** Live records: not tombstones, and not dependents of a tombstoned conversation. Sorted by id. */
export function liveRecords(state: VaultState): VaultRecord[] {
  const out: VaultRecord[] = []
  for (const record of state.latest.values()) {
    if (isTombstone(record)) continue
    const parent = conversationIdOf(record)
    if (parent !== null) {
      const held = state.latest.get(parent)
      if (held && isTombstone(held)) continue
    }
    out.push(record)
  }
  return out.sort(byId)
}

export function tombstones(state: VaultState): TombstoneRecord[] {
  const out: TombstoneRecord[] = []
  for (const record of state.latest.values()) if (isTombstone(record)) out.push(record)
  return out.sort(byId)
}

/** Every held record sorted by id: the content of a checkpoint. */
export function checkpointRecords(state: VaultState): VaultRecord[] {
  return [...state.latest.values()].sort(byId)
}

/** Live items per record type, plus `tombstone` for deleted items. Keys sorted. */
export function countRecords(state: VaultState): Record<string, number> {
  const counts = new Map<string, number>()
  for (const record of liveRecords(state)) counts.set(record.t, (counts.get(record.t) ?? 0) + 1)
  const dead = tombstones(state).length
  if (dead > 0) counts.set('tombstone', dead)
  const out: Record<string, number> = {}
  for (const key of [...counts.keys()].sort()) out[key] = counts.get(key)!
  return out
}

function byId(a: VaultRecord, b: VaultRecord): number {
  return a.id < b.id ? -1 : a.id > b.id ? 1 : 0
}
