import type { DeletionActions } from './job'

/** Concrete deletion dependencies, factored for realistic unit tests. Each
 * function deletes only the caller UID and must be idempotent. */
export interface AccountDeletionDependencies {
  assertOperationsDrained(uid: string): Promise<void>
  markRevenueCat(uid: string): Promise<void>
  deleteCardGame(uid: string): Promise<void>
  deleteFirestore(uid: string): Promise<void>
  deleteVectors(uid: string): Promise<void>
  deleteMedia(uid: string): Promise<void>
  verifyFirestore(uid: string): Promise<boolean>
  deleteIdentity(uid: string): Promise<void>
}

/** Recheck the Firestore operation barrier before every step. The marker stops
 * new leases; a stale lease deliberately prevents destructive work. */
export function createDeletionActions(d: AccountDeletionDependencies): DeletionActions {
  const guarded = (fn: (uid: string) => Promise<void>) => async (uid: string) => {
    await d.assertOperationsDrained(uid)
    await fn(uid)
  }
  return {
    mark_revenuecat: guarded(uid => d.markRevenueCat(uid)),
    delete_firestore: guarded(async uid => { await d.deleteCardGame(uid); await d.deleteFirestore(uid) }),
    delete_vectors: guarded(uid => d.deleteVectors(uid)),
    delete_media: guarded(uid => d.deleteMedia(uid)),
    final_media_sweep: guarded(async uid => { await d.deleteMedia(uid); await d.deleteCardGame(uid) }),
    verify_stores: guarded(async uid => {
      if (!(await d.verifyFirestore(uid))) throw new Error('Firestore account data remains')
      // These adapters delete and independently query for remaining records.
      await d.deleteVectors(uid)
      await d.deleteMedia(uid)
      await d.deleteCardGame(uid)
    }),
    delete_auth: guarded(uid => d.deleteIdentity(uid)),
  }
}
