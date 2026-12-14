// Binds a vault session to the signed-in Firebase user.
//
// One session exists per signed-in account. It is created the first time a
// repository function runs for a vault account and closed the moment that
// account signs out or another one signs in. The next account gets its own
// session, object store, catalog client and caches; the only thing that stays
// on the device is the previous account's pending operation rows, which a
// session of another account cannot read.

import { onAuthStateChanged } from 'firebase/auth'
import { auth } from '@/lib/firebase'
import { indexEntryChunks, removeEntryChunks } from '@/lib/search/chunkIndex'
import { sessionVaultKey } from '../format/sessionKey'
import { AccountChangedError } from '../storage/objectUrls'
import { SignedUrlObjectStore } from '../storage/signedUrlStore'
import { OBJECT_URLS_PATH } from '../storage/objectUrls'
import { CLIENT_FORMAT_VERSION, CatalogClient, FORMAT_HEADER, type VaultAccount } from '../sync/catalogClient'
import { PendingOperationStore } from '../sync/pendingStore'
import { VaultSession } from './session'

export const DEFAULT_POLL_MS = 30_000

let current: { uid: string; generation: number; session: Promise<VaultSession> } | null = null
let listening = false

function closeCurrent(): void {
  const closing = current
  current = null
  void closing?.session.then((s) => s.dispose()).catch(() => {})
}

function listen(): void {
  if (listening) return
  listening = true
  onAuthStateChanged(auth, (user) => {
    if (current && user?.uid !== current.uid) closeCurrent()
  })
}

/**
 * The object URL route checks the client's vault format before it signs a
 * write. Add the header to calls to that route only: requests to storage must
 * carry exactly the signed headers and nothing else.
 */
function withFormatHeader(endpoint: string): typeof fetch {
  return (input, init) => {
    const url = typeof input === 'string' ? input : input instanceof URL ? input.href : input.url
    if (url !== endpoint) return fetch(input, init)
    const headers = new Headers(init?.headers)
    headers.set(FORMAT_HEADER, String(CLIENT_FORMAT_VERSION))
    return fetch(input, { ...init, headers })
  }
}

async function open(uid: string, account: VaultAccount): Promise<VaultSession> {
  const user = auth.currentUser
  if (!user || user.uid !== uid) throw new AccountChangedError()
  const pending = new PendingOperationStore(uid)
  const deviceId = await pending.deviceId()
  if (auth.currentUser?.uid !== uid) throw new AccountChangedError()
  const currentAccount = () => auth.currentUser?.uid ?? null
  const getToken = (forceRefresh: boolean) => user.getIdToken(forceRefresh)
  const store = new SignedUrlObjectStore({
    account: uid,
    currentAccount,
    getToken,
    storageGeneration: account.storageGeneration,
    fetch: withFormatHeader(OBJECT_URLS_PATH),
  })
  const session = new VaultSession({
    uid,
    account,
    store,
    catalog: new CatalogClient({ account: uid, currentAccount, getToken, deviceId }),
    pending,
    dek: sessionVaultKey,
    deviceId,
    pollMs: DEFAULT_POLL_MS,
    // Bound to this account: a call that lands after another user signed in is skipped.
    searchIndex: {
      index: (entryId, content, createdAt) => indexEntryChunks(entryId, content, createdAt, uid),
      remove: (entryId) => removeEntryChunks(entryId, uid),
    },
  })
  // Uncommitted changes must not be dropped by the browser under storage pressure.
  void globalThis.navigator?.storage?.persist?.().catch(() => {})
  void session.start().catch(() => {})
  return session
}

/** The session of the signed-in vault account, created on first use. */
export function browserVaultSession(uid: string, account: VaultAccount): Promise<VaultSession> {
  listen()
  if (current && (current.uid !== uid || current.generation !== account.storageGeneration)) closeCurrent()
  if (!current) {
    const session = open(uid, account)
    current = { uid, generation: account.storageGeneration, session }
    session.catch(() => {
      if (current?.session === session) current = null
    })
  }
  return current.session
}

/** Close the session, for example right before sign-out. Pending changes stay stored. */
export function closeBrowserVaultSession(): void {
  closeCurrent()
}
