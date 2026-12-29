import type { CreateTextEntryInput } from '@/lib/vault/repo/journals'
import type { CognitiveMapGeneration, JournalEntry } from '@/lib/firestore/models'
import * as vaultJournals from '@/lib/vault/repo/journals'
import { vaultRoute, vaultStream } from './runtime'

export type { CreateTextEntryInput } from '@/lib/vault/repo/journals'

export const createTextEntry = (input: CreateTextEntryInput, id?: string): Promise<string> =>
  vaultRoute(
    (session) => vaultJournals.createTextEntry(session, input, id),
    m => m.create(input, id),
  )

export const streamEntries = (
  uid: string,
  onData: (entries: JournalEntry[]) => void,
  onError?: (e: unknown) => void,
): (() => void) =>
  vaultStream(
    (session) => vaultJournals.streamEntries(session, uid, onData, onError),
    onError,
    m => m.watch(onData, onError),
  )

export const loadMoreEntries = (): Promise<boolean> =>
  vaultRoute(
    (session) => vaultJournals.loadMoreEntries(session),
    () => false,
  )

export const getEntry = (id: string): Promise<JournalEntry | null> =>
  vaultRoute(
    (session) => vaultJournals.getEntry(session, id),
    async m => (await m.list()).find(e => e.id === id) ?? null,
  )

/**
 * One entry, live. `onData(null)` means it does not exist, was deleted, does
 * not decrypt or belongs to someone else: the page shows the same state for
 * all four. `onMissing` tells "not found" apart for a screen that wants to.
 */
export const streamEntry = (
  id: string,
  onData: (entry: JournalEntry | null) => void,
  onError?: (e: unknown) => void,
  onMissing?: () => void,
): (() => void) =>
  vaultStream(
    (session) =>
      vaultJournals.streamEntry(
        session,
        id,
        (entry) => {
          if (entry === null) onMissing?.()
          onData(entry)
        },
        onError,
      ),
    onError,
    m => m.watch(rows => {
      const entry = rows.find(e => e.id === id) ?? null
      if (!entry) onMissing?.()
      onData(entry)
    }, onError),
  )

export const updateContent = (id: string, content: string, contentEditedAt?: Date): Promise<void> =>
  vaultRoute(
    (session) => vaultJournals.updateContent(session, id, content, contentEditedAt),
    m => m.edit(id, { content, editedAt: contentEditedAt ?? new Date() }),
  )

export const updateCognitiveMap = (id: string, generation: CognitiveMapGeneration): Promise<void> =>
  vaultRoute(
    (session) => vaultJournals.updateCognitiveMap(session, id, generation),
    m => m.edit(id, { map: generation }),
  )

export const applyEntryEdit = (
  id: string,
  title: string,
  content: string,
  editFields: string[],
  contentEditedAt?: Date,
): Promise<void> =>
  vaultRoute(
    (session) => vaultJournals.applyEntryEdit(session, id, title, content, editFields, contentEditedAt),
    m => m.edit(id, { title, content, fields: editFields, editedAt: contentEditedAt }),
  )

export const setExcludeFromShare = (id: string, value: boolean): Promise<void> =>
  vaultRoute(
    (session) => vaultJournals.setExcludeFromShare(session, id, value),
    m => m.edit(id, { exclude: value }),
  )

export const deleteEntry = (id: string): Promise<void> =>
  vaultRoute(
    (session) => vaultJournals.deleteEntry(session, id),
    m => m.edit(id, null),
  )

export const getEntriesByIds = (ids: string[]): Promise<Map<string, JournalEntry>> =>
  vaultRoute(async session => {
    const entries = await vaultJournals.getEntries(session, ids)
    return new Map(entries.map(entry => [entry.id, entry]))
  }, async m => new Map((await m.list()).filter(e => ids.includes(e.id)).map(e => [e.id, e])))
