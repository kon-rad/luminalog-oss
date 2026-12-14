// What a dry run or a migration reports. Nothing in a report is journal
// content: it holds counts, document IDs, object keys and reasons.

import type { MappingRow } from './inventory.ts'
import type { MapStats } from './mapping.ts'

/** Counts per vault record type. `message` counts messages, not batches. */
export interface Counts {
  entry: number
  conversation: number
  message: number
  report: number
  memory: number
  state: number
  profile: number
  preferences: number
}

export function emptyCounts(): Counts {
  return { entry: 0, conversation: 0, message: 0, report: 0, memory: 0, state: 0, profile: 0, preferences: 0 }
}

export function sameCounts(a: Counts, b: Counts): boolean {
  return (Object.keys(emptyCounts()) as (keyof Counts)[]).every((k) => a[k] === b[k])
}

export interface QuarantineItem {
  /** Collection path of the document. */
  path: string
  id: string
  /** For example `decrypt_failed:title` or `unknown_encrypted_field:notes`. */
  reason: string
}

export interface RefusedMediaItem {
  path: string
  id: string
  /** The stored object key the vault object URL route would refuse. */
  key: string
  reason: string
}

export interface UnmappedResult {
  id: string
  blocker: string
  label: string
  /** Null when the collection cannot be counted from a client. */
  count: number | null
  blocksSwitch: boolean
  /** Stays in Firestore after the switch and is not copied into the vault. */
  leftOnFirebase: boolean
  note?: string
}

export type BlockerCode =
  | 'unmapped_collection'
  | 'uncountable_collection'
  | 'quarantine'
  | 'refused_media_key'
  | 'pending_recording'
  | 'no_recovery_slot'
  | 'missing_media'
  | 'count_mismatch'
  | 'message_order'
  | 'vault_verify'
  | 'sample_decrypt'

export interface Blocker {
  code: BlockerCode
  message: string
}

export interface ReadCounts {
  /** Firestore reads billed to this run: one per document, one per empty page, one per 1000 counted. */
  thisRun: number
  /** Including earlier interrupted attempts that this run resumed from. */
  cumulative: number
  probes: number
  copy: number
  delta: number
  /** Estimated reads of the part of a full run that this run did not do. Zero after a completed migration. */
  estimatedRemaining: number
  formula: string
}

export const READ_FORMULA =
  'copy = 1 (users doc) + J + C + M + R + E + I + F + S + one read per empty or exactly full last page + 10 probe counts; ' +
  'delta after the fence = 1 (users doc) + C (chat docs) + C (one message count per chat) + S + 6 collection counts ' +
  '+ changed documents (journals changed since the copy when the index journals(userId, updatedAt) exists, otherwise J again; ' +
  'messages newer than the last copied one in each changed chat; reports, encouragements, inputs and facts newer than the copy start minus the lookback). ' +
  'J journals, C chats, M messages, R daily reports, E encouragements, I mirror inputs, F facts, S fact state documents. ' +
  'A count costs one read per 1000 documents counted.'

export type Outcome = 'dry-run' | 'switched' | 'blocked' | 'failed' | 'cancelled' | 'aborted'

export interface MigrationReport {
  mode: 'dry-run' | 'migrate'
  outcome: Outcome
  uid: string
  runId: string | null
  vaultId: string | null
  startedAtMs: number
  finishedAtMs: number
  /** Documents found in Firestore, by the record type they map to. */
  source: Counts
  /** Live records in the vault, or null when nothing was written. */
  vault: Counts | null
  vaultRevision: number
  mapping: MappingRow[]
  quarantine: QuarantineItem[]
  refusedMedia: RefusedMediaItem[]
  /** Chats whose call recording is still being uploaded or finalized. */
  pendingRecordings: string[]
  unmapped: UnmappedResult[]
  /** Fields of users/{uid} that are neither mapped nor known to stay on Firebase. */
  unclassifiedUserFields: string[]
  stats: MapStats
  media: {
    refs: number
    checked: number
    missing: string[]
    /** Total size of the referenced media objects that answered HEAD with a length. */
    bytes: number
  }
  estimatedBytes: {
    /** JSON size of every record. */
    recordsPlaintext: number
    /** Records as stored: one encrypted, base64 segment per commit, plus manifests and the pointer. */
    vaultObjects: number
  }
  delta: {
    ran: boolean
    /** `narrow` or `rescan` per collection. */
    strategy: Record<string, string>
    recordsWritten: number
    tombstones: number
    /** False when the narrow journals query has no index and the delta must read journals again. */
    journalsIndexAvailable: boolean | null
  }
  firestoreReads: ReadCounts
  blockers: Blocker[]
  /** Short log of what happened, in order. */
  steps: string[]
  error?: string
}
