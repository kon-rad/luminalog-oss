// Journal entries, whichever store the account is on.
//
// Every function has the name, parameters and result of the one in
// `lib/firestore/journals.ts`. For a Firestore account the call is passed
// straight to that module. For a vault account it goes to
// `lib/vault/repo/journals.ts`. `streamEntry` and `loadMoreEntries` are new:
// the first replaces the single-document listener the entry page opens
// itself, the second asks a vault timeline for its next page of 20.

import { doc, onSnapshot } from 'firebase/firestore'
import { auth, db } from '@/lib/firebase'
import { getCachedDEK } from '@/lib/crypto/dek'
import { decodeEntry } from '@/lib/firestore/codec'
import * as firestoreJournals from '@/lib/firestore/journals'
import type { CognitiveMapGeneration, JournalEntry } from '@/lib/firestore/models'
import * as vaultJournals from '@/lib/vault/repo/journals'
import { backendResolver, route, routeStream } from './runtime'

export type { CreateTextEntryInput } from '@/lib/firestore/journals'

export const createTextEntry = (input: firestoreJournals.CreateTextEntryInput, id?: string): Promise<string> =>
  route(
    () => firestoreJournals.createTextEntry(input, id),
    (session) => vaultJournals.createTextEntry(session, input, id),
  )

export const streamEntries = (
  uid: string,
  onData: (entries: JournalEntry[]) => void,
  onError?: (e: unknown) => void,
): (() => void) =>
  routeStream(
    () => firestoreJournals.streamEntries(uid, onData, onError),
    (session) => vaultJournals.streamEntries(session, uid, onData, onError),
    onError,
  )

/**
 * Show the next page of entries. A Firestore stream already holds every entry,
 * so this answers false there. On a vault account it answers whether a stream
 * had another page to load.
 */
export const loadMoreEntries = (): Promise<boolean> =>
  route(
    () => false,
    (session) => vaultJournals.loadMoreEntries(session),
  )

export const getEntry = (id: string): Promise<JournalEntry | null> =>
  route(
    () => firestoreJournals.getEntry(id),
    (session) => vaultJournals.getEntry(session, id),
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
  routeStream(
    () => {
      let latest = 0
      return onSnapshot(
        doc(db, 'journals', id),
        (snap) => {
          const seq = ++latest
          if (!snap.exists()) {
            onMissing?.()
            onData(null)
            return
          }
          const dek = getCachedDEK()
          if (!dek) {
            onError?.(new Error('requireDEK: no encryption key loaded'))
            return
          }
          decodeEntry(id, snap.data(), dek)
            .then((entry) => {
              if (seq !== latest) return
              onData(entry && entry.userId === auth.currentUser?.uid ? entry : null)
            })
            .catch((err) => {
              if (seq === latest) onError?.(err)
            })
        },
        (err) => onError?.(err),
      )
    },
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
  )

export const updateContent = (id: string, content: string, contentEditedAt?: Date): Promise<void> =>
  route(
    () => firestoreJournals.updateContent(id, content, contentEditedAt),
    (session) => vaultJournals.updateContent(session, id, content, contentEditedAt),
  )

export const updateCognitiveMap = (id: string, generation: CognitiveMapGeneration): Promise<void> =>
  route(
    () => firestoreJournals.updateCognitiveMap(id, generation),
    (session) => vaultJournals.updateCognitiveMap(session, id, generation),
  )

export const applyEntryEdit = (
  id: string,
  title: string,
  content: string,
  editFields: string[],
  contentEditedAt?: Date,
): Promise<void> =>
  route(
    () => firestoreJournals.applyEntryEdit(id, title, content, editFields, contentEditedAt),
    (session) => vaultJournals.applyEntryEdit(session, id, title, content, editFields, contentEditedAt),
  )

export const setExcludeFromShare = (id: string, value: boolean): Promise<void> =>
  route(
    () => firestoreJournals.setExcludeFromShare(id, value),
    (session) => vaultJournals.setExcludeFromShare(session, id, value),
  )

export const deleteEntry = (id: string): Promise<void> =>
  route(
    () => firestoreJournals.deleteEntry(id),
    (session) => vaultJournals.deleteEntry(session, id),
  )

/**
 * Ask the server to index an entry. The server reads the entry from Firestore,
 * which holds nothing new for a vault account, so there the call is skipped.
 * Never throws, on either backend.
 */
export const requestIndex = async (journalId: string): Promise<void> => {
  try {
    const state = await backendResolver().resolve()
    if (state.kind === 'firestore') await firestoreJournals.requestIndex(journalId)
  } catch {
    // Swallowed by design, as in the Firestore module.
  }
}
