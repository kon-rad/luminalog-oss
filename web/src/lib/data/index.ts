// The data layer the app imports journal content from.
//
//   import { streamEntries, createTextEntry } from '@/lib/data/journals'
//   import { streamChats, createChat } from '@/lib/data/chats'
//   import { conversationContext, saveMessage } from '@/lib/data/conversation'
//   import { streamProfile } from '@/lib/data/profile'
//
// Each function has the signature of its `lib/firestore/` counterpart and picks
// the store per account (see `backend.ts`). This module exports what a screen
// needs to show the state of that choice and of synchronization.

import { auth } from '@/lib/firebase'
import type { SyncStatus } from '@/lib/vault/sync/engine'
import { PendingOperationStore } from '@/lib/vault/sync/pendingStore'
import type { BackendState } from './backend'
import { backendResolver } from './runtime'

export { JournalUnavailableError, isJournalUnavailable, type BackendState, type UnavailableReason } from './backend'
export type { SyncStatus, SyncBlock, SyncPhase } from '@/lib/vault/sync/engine'
export { planEntryEdit, type EntryEditPlan } from '@/lib/firestore/entryEdit'
export { needsCognitiveMap } from '@/lib/firestore/codec'

/** Which store the signed-in account is on. Asked once per account and session. */
export function journalBackend(): Promise<BackendState> {
  return backendResolver().resolve()
}

/** Ask the API again, for example from a "try again" button on the unavailable screen. */
export function recheckJournalBackend(): Promise<BackendState> {
  return backendResolver().recheck()
}

/** Called whenever an account's store is determined. Returns the unsubscribe function. */
export function subscribeJournalBackend(listener: (uid: string, state: BackendState) => void): () => void {
  return backendResolver().subscribe(listener)
}

const IDLE: SyncStatus = { phase: 'idle', block: null, pending: 0, detail: {}, notes: [] }

/**
 * Live synchronization state of a vault account: pending count, offline, and
 * the reasons writing stopped (`stale_generation`, `writes_paused`,
 * `client_update_required`). A Firestore account always reports idle.
 */
export function subscribeSyncStatus(listener: (status: SyncStatus) => void): () => void {
  let stopped = false
  let unsubscribe: (() => void) | null = null
  void (async () => {
    try {
      const resolver = backendResolver()
      const state = await resolver.resolve()
      if (stopped) return
      if (state.kind !== 'vault') {
        listener(IDLE)
        return
      }
      const session = await resolver.session(state)
      if (stopped) return
      listener(session.engine.status)
      unsubscribe = session.engine.subscribe(listener)
    } catch {
      if (!stopped) listener(IDLE)
    }
  })()
  return () => {
    stopped = true
    unsubscribe?.()
  }
}

/**
 * Changes staged on this device that have not been committed. Ask before
 * signing out when this is not zero: they stay on the device, but only this
 * account can finish them.
 */
export async function pendingChangeCount(): Promise<number> {
  const uid = auth.currentUser?.uid
  if (!uid || typeof indexedDB === 'undefined') return 0
  // Read from the device, not from a session: the count must be right even
  // when the vault cannot be reached.
  return new PendingOperationStore(uid).count()
}

/** Pull remote changes and push local ones now, for example when the tab regains focus. */
export async function syncNow(): Promise<void> {
  const resolver = backendResolver()
  const state = await resolver.resolve()
  if (state.kind === 'vault') await (await resolver.session(state)).refresh()
}
