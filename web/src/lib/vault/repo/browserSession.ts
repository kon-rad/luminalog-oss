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
import { CLIENT_FORMAT_VERSION, CatalogClient, type VaultAccount } from '../sync/catalogClient'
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
    // The object URL route checks the client's vault format before it signs a write.
    formatVersion: account.fileMode ? 2 : CLIENT_FORMAT_VERSION,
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
      index: (entryId, content, createdAt, revision) => indexEntryChunks(entryId, content, createdAt, uid, revision),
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
  if (account.documentFormat) {
    closeCurrent()
    return Promise.reject(new Error('Markdown requires the native document repository'))
  }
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

/** Shared by native entry and whole-conversation callers after account discovery. */
export async function browserDocumentRepository(uid: string, account: VaultAccount) {
  if (!account.documentFormat) return browserVaultSession(uid, account)
  closeCurrent()
  const user = auth.currentUser
  if (!user || user.uid !== uid) throw new AccountChangedError()
  const currentAccount = () => auth.currentUser?.uid ?? null
  const catalog = new CatalogClient({ account: uid, currentAccount,
    getToken: force => user.getIdToken(force), deviceId: '' })
  const { MarkdownRepository } = await import('./markdown')
  const key = () => {
    if (auth.currentUser !== user) throw new AccountChangedError()
    return sessionVaultKey()
  }
  key()
  return new MarkdownRepository(uid, account, key, body => catalog.markdown(body))
}
