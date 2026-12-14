// The backend resolver of the running app, bound to the signed-in Firebase
// user, and the two helpers every data function is built from.

import { onAuthStateChanged } from 'firebase/auth'
import { auth } from '@/lib/firebase'
import { browserVaultSession } from '@/lib/vault/repo/browserSession'
import type { VaultSession } from '@/lib/vault/repo/session'
import { CATALOG_BASE_PATH, catalogErrorFor, parseAccount, type AccountResponse } from '@/lib/vault/sync/catalogClient'
import { PendingOperationStore } from '@/lib/vault/sync/pendingStore'
import { BackendResolver, JournalUnavailableError, type BackendState } from './backend'

const ACCOUNT_TIMEOUT_MS = 5_000
const LAST_KNOWN = 'backend'

async function fetchAccount(uid: string): Promise<AccountResponse> {
  const user = auth.currentUser
  if (!user || user.uid !== uid) throw new Error('Account changed. Please retry.')
  const ask = async (forceRefresh: boolean) =>
    fetch(`${CATALOG_BASE_PATH}/account`, {
      method: 'GET',
      headers: { authorization: `Bearer ${await user.getIdToken(forceRefresh)}` },
      cache: 'no-store',
      signal: AbortSignal.timeout(ACCOUNT_TIMEOUT_MS),
    })
  let res = await ask(false)
  if (res.status === 401) res = await ask(true)
  if (auth.currentUser?.uid !== uid) throw new Error('Account changed. Please retry.')
  const body: unknown = await res.json().catch(() => null)
  if (!res.ok) throw catalogErrorFor(res.status, (body ?? {}) as Record<string, unknown>)
  return parseAccount(body)
}

function createBrowserResolver(): BackendResolver {
  const resolver = new BackendResolver({
    currentUid: () => auth.currentUser?.uid ?? null,
    fetchAccount,
    lastKnown: {
      get: (uid) => new PendingOperationStore(uid).getMeta<'vault' | 'firestore'>(LAST_KNOWN),
      set: (uid, backend) => new PendingOperationStore(uid).setMeta(LAST_KNOWN, backend),
    },
    openSession: browserVaultSession,
  })
  // The answer belongs to one account. A different user starts from nothing.
  let seen: string | null = auth.currentUser?.uid ?? null
  onAuthStateChanged(auth, (user) => {
    const next = user?.uid ?? null
    if (next !== seen) resolver.forget()
    seen = next
  })
  return resolver
}

let active: BackendResolver | null = null

export function backendResolver(): BackendResolver {
  return (active ??= createBrowserResolver())
}

/** Test support: replace the resolver, or pass null to restore the default. */
export function setBackendResolver(resolver: BackendResolver | null): void {
  active = resolver
}

/** Run the Firestore function for a Firestore account, the vault one for a vault account. */
export async function route<T>(
  firestore: () => Promise<T> | T,
  vault: (session: VaultSession) => Promise<T> | T,
): Promise<T> {
  const resolver = backendResolver()
  const state: BackendState = resolver.peek() ?? (await resolver.resolve())
  if (state.kind === 'firestore') return firestore()
  if (state.kind === 'unavailable') throw new JournalUnavailableError(state.reason)
  return vault(await resolver.session(state))
}

/**
 * The same for a live stream. Returns the unsubscribe function at once. A
 * Firestore account whose backend is already known attaches in the same tick,
 * exactly as a direct call to the Firestore module would.
 */
export function routeStream(
  firestore: () => () => void,
  vault: (session: VaultSession) => () => void,
  onError?: (e: unknown) => void,
): () => void {
  const resolver = backendResolver()
  if (resolver.peek()?.kind === 'firestore') return firestore()
  let stopped = false
  let unsubscribe: (() => void) | null = null
  void (async () => {
    try {
      const state = await resolver.resolve()
      if (stopped) return
      if (state.kind === 'firestore') unsubscribe = firestore()
      else if (state.kind === 'unavailable') onError?.(new JournalUnavailableError(state.reason))
      else {
        const session = await resolver.session(state)
        if (stopped) return
        unsubscribe = vault(session)
      }
    } catch (err) {
      if (!stopped) onError?.(err)
    }
  })()
  return () => {
    stopped = true
    unsubscribe?.()
  }
}
