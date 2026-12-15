// Binds the signed URL store to the signed-in Firebase user.
//
// The store belongs to the account that was signed in when it was created. It
// closes itself the moment that account signs out or another one signs in:
// requests in flight are aborted, queued ones fail with AccountChangedError,
// and nothing more is sent. A new account needs a new store.

import { onAuthStateChanged } from 'firebase/auth'
import { auth } from '@/lib/firebase'
import { AccountChangedError } from './objectUrls'
import { SignedUrlObjectStore, type SignedUrlStoreOptions } from './signedUrlStore'

export type SessionVaultStoreOptions = Pick<
  SignedUrlStoreOptions,
  'storageGeneration' | 'listKeys' | 'endpoint' | 'formatVersion' | 'migrationRunId'
>

/** A vault object store for the user who is signed in now. Throws AccountChangedError when nobody is. */
export function createSessionVaultStore(options: SessionVaultStoreOptions = {}): SignedUrlObjectStore {
  const user = auth.currentUser
  if (!user) throw new AccountChangedError()
  const store = new SignedUrlObjectStore({
    ...options,
    account: user.uid,
    currentAccount: () => auth.currentUser?.uid ?? null,
    getToken: (forceRefresh) => user.getIdToken(forceRefresh),
  })
  const unsubscribe = onAuthStateChanged(auth, (next) => {
    if (next?.uid === user.uid) return
    store.dispose()
    unsubscribe()
  })
  return store
}
