// The Firestore inventory the migrator works from: which collections map to
// which vault record, and which collections hold personal data with no mapping
// yet. The second list is counted for the report. Nothing in it stops a switch
// today: those collections stay on Firebase and keep working there.

import { DOCUMENT_ID, type SourceCollection } from './source.ts'

export type CollectionKey =
  | 'user'
  | 'journals'
  | 'chats'
  | 'dailyReports'
  | 'encouragements'
  | 'mirrorInputs'
  | 'facts'
  | 'factState'

/** Order of the copy. The user document is first because the vault header needs its key slots. */
export const COPY_ORDER: CollectionKey[] = [
  'user', 'journals', 'chats', 'dailyReports', 'encouragements', 'mirrorInputs', 'facts', 'factState',
]

export function collectionFor(key: Exclude<CollectionKey, 'user'>, uid: string): SourceCollection {
  switch (key) {
    case 'journals':
      return { path: 'journals', filters: [{ field: 'userId', op: '==', value: uid }] }
    case 'chats':
      return { path: 'chats', filters: [{ field: 'userId', op: '==', value: uid }] }
    case 'dailyReports':
      return { path: `dailyReports/${uid}/days` }
    case 'encouragements':
      return { path: `dailyEncouragements/${uid}/messages` }
    case 'mirrorInputs':
      return { path: `dailyEncouragements/${uid}/inputs` }
    case 'facts':
      return { path: `userFacts/${uid}/facts` }
    case 'factState':
      return { path: `userFacts/${uid}/state` }
  }
}

export interface MappingRow {
  source: string
  record: string
  note?: string
}

/** Firestore path to vault record. Shown in reports and documentation. */
export const MAPPING_TABLE: MappingRow[] = [
  { source: 'journals/{id}', record: 'entry', note: 'ID kept. Media referenced in place' },
  { source: 'chats/{id}', record: 'conversation', note: 'ID kept. Call recording referenced in place' },
  { source: 'chats/{id}/messages/{id}', record: 'messages', note: 'Batches of at most 50, ID <chatId>#<batch>' },
  { source: 'users/{uid} biography, profileDetails', record: 'profile', note: 'Single record "profile"' },
  { source: 'users/{uid} timezone, summaryConfig, dailyPrompt', record: 'preferences', note: 'Single record "preferences"' },
  { source: 'dailyReports/{uid}/days/{id}', record: 'report (daily)', note: 'ID report:daily:<id>' },
  { source: 'dailyEncouragements/{uid}/messages/{id}', record: 'report (encouragement)', note: 'ID report:encouragement:<id>' },
  { source: 'dailyEncouragements/{uid}/inputs/{dateKey}', record: 'report (mirror-inputs)', note: 'ID report:mirror-inputs:<dateKey>' },
  { source: 'userFacts/{uid}/facts/{id}', record: 'memory', note: 'ID kept' },
  { source: 'userFacts/{uid}/state/{id}', record: 'state', note: 'ID state:<id>' },
]

export interface UnmappedCollection {
  id: string
  /** Cutover blocker number in the migration plan. */
  blocker: string
  label: string
  /** Null when the client cannot count it (no list permission, or IDs unknown). */
  collection: ((uid: string) => SourceCollection) | null
  /**
   * True only for a collection that must be empty before a switch. No
   * collection is listed that way today; the check stays for a future one.
   */
  blocksSwitch: boolean
  /**
   * True for data that stays in Firestore after the switch and is not copied
   * into the vault. The report lists it as left on Firebase, not migrated.
   */
  leftOnFirebase?: boolean
  note?: string
}

const facts = (name: string) => (uid: string): SourceCollection => ({ path: `userFacts/${uid}/${name}` })

const LEFT = 'Left on Firebase, not migrated.'

const leftGraph = (id: string, label: string, name: string): UnmappedCollection => ({
  id,
  blocker: 'B3',
  label,
  collection: facts(name),
  blocksSwitch: false,
  leftOnFirebase: true,
  note: `${LEFT} The app keeps reading and writing it in Firestore after the switch.`,
})

/**
 * Personal data in Firestore that no vault record carries yet. Persona data,
 * the graph candidate and owner collections and the info archive are left on
 * Firebase: they are not copied, never block a switch and need no confirmation.
 * The graph source registry is replaced by the catalog.
 */
export const UNMAPPED_COLLECTIONS: UnmappedCollection[] = [
  // Personas are not part of the vault yet and will be adapted later. Their
  // data stays where it is: it never blocks a switch and needs no confirmation.
  {
    id: 'personaChats',
    blocker: 'B1',
    label: 'Persona conversations (personaChats_dev and their messages)',
    collection: (uid) => ({ path: 'personaChats_dev', filters: [{ field: 'userId', op: '==', value: uid }] }),
    blocksSwitch: false,
    leftOnFirebase: true,
    note: `${LEFT} The count is of conversations; their messages are not counted.`,
  },
  {
    id: 'personaMemories',
    blocker: 'B2',
    label: 'Persona memories (personaMemories/{uid}/personas/{personaId}/memories and state)',
    collection: null,
    blocksSwitch: false,
    leftOnFirebase: true,
    note: `${LEFT} The rules do not let a client list persona IDs, so this cannot be counted from here.`,
  },
  // Graph suggestions, owner decisions and the info archive are treated the
  // same way as personas (owner decision): left where they are.
  leftGraph('graphCandidates', 'Graph candidates', 'graphCandidates'),
  leftGraph('graphCandidateTombstones', 'Graph candidate tombstones', 'graphCandidateTombstones'),
  leftGraph('graphOwnerMentionDecisions', 'Graph owner mention decisions', 'graphOwnerMentionDecisions'),
  leftGraph('graphOwnerRelationDecisions', 'Graph owner relation decisions', 'graphOwnerRelationDecisions'),
  leftGraph('graphOwnerIdentities', 'Graph owner identities', 'graphOwnerIdentities'),
  leftGraph('graphOwnerRelationships', 'Graph owner relationships', 'graphOwnerRelationships'),
  leftGraph('graphOwnerNotes', 'Graph owner notes', 'graphOwnerNotes'),
  {
    id: 'infoArchive',
    blocker: 'B4',
    label: 'Info archive (users/{uid}/infoArchive)',
    collection: (uid) => ({ path: `users/${uid}/infoArchive` }),
    blocksSwitch: false,
    leftOnFirebase: true,
    note: `${LEFT} The app keeps reading and writing it in Firestore after the switch.`,
  },
  {
    id: 'graphSourceRegistry',
    blocker: 'B6',
    label: 'Graph source registry',
    collection: facts('graphSourceRegistry'),
    blocksSwitch: false,
    note: 'Replaced by item revisions in the catalog. Incarnation and generation are carried in the entry and conversation records.',
  },
]

export interface DeltaRule {
  /** Field for the narrow "changed since the copy" query, or null to read the collection again. */
  field: string | null
  kind?: 'timestamp' | 'dateId'
}

/**
 * How the final delta looks for changes without reading a collection again.
 * Every rule is followed by a count comparison; a mismatch falls back to
 * reading that one collection again.
 */
export const DELTA_RULES: Record<Exclude<CollectionKey, 'user' | 'chats'>, DeltaRule> = {
  // Needs the composite index journals(userId ASC, updatedAt ASC), declared in
  // the repository's firestore.indexes.json. The query filters on userId ==,
  // updatedAt > and orders by updatedAt ascending. Without the index the query
  // fails and the collection is read again.
  journals: { field: 'updatedAt', kind: 'timestamp' },
  // Report IDs start with the date, and a report is written once.
  dailyReports: { field: DOCUMENT_ID, kind: 'dateId' },
  encouragements: { field: 'createdAt', kind: 'timestamp' },
  mirrorInputs: { field: 'createdAt', kind: 'timestamp' },
  facts: { field: 'updatedAt', kind: 'timestamp' },
  factState: { field: null },
}
