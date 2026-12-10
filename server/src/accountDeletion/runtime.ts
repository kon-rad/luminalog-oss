import type { Auth } from 'firebase-admin/auth'
import type { Firestore } from 'firebase-admin/firestore'
import type { S3Client } from '@aws-sdk/client-s3'
import type { AccountVectorCollection } from './storageAdapters'
import { deleteAccountVectors, deleteCardGameMedia, deletePrivateMedia } from './storageAdapters'
import { deleteOwnedCardGameAnswers } from './cardGameData'
import { deleteOwnedFirestoreData, verifyOwnedFirestoreDataAbsent } from './firestoreData'
import { markRevenueCatAccountDeleted } from './revenueCat'
import { deleteFirebaseIdentity } from './authAdapter'
import { createDeletionActions } from './actions'
import { FirestoreDeletionJobStore } from './firestoreJobStore'
import { createDeletionScheduler, deletionRuntimeReadiness } from './scheduler'
import { createDeletionRouter } from './routes'
import { cleanupExpiredReceipts } from './receiptCleanup'
import { consumeDeletionProof } from '../services/deletionProof'

export interface ProductionDeletionDependencies {
  db: Firestore
  auth: Auth
  s3: S3Client
  bucket: string
  personaSuffix: string
  revenueCatProjectID: string
  revenueCatSecret: string
  vectorCollections: () => Promise<AccountVectorCollection[]>
}

/** A marker prevents new leases. Existing (including stale) leases must be
 * resolved before deleting data; wall-clock expiration is not proof of drain. */
export async function assertAccountOperationsDrained(db: Firestore, uid: string): Promise<void> {
  const marker = await db.collection('accountDeletionMarkers').doc(uid).get()
  if (!marker.exists) throw new Error('Account deletion marker missing')
  const operations = await db.collection('accountOperationLeases').doc(uid).collection('operations').limit(1).get()
  if (!operations.empty) throw new Error('Account operations remain active')
}

/** Compose actual storage adapters. Exposing the router and starting the timer
 * remain forbidden until the independent preflight says every drain is proven. */
export function createProductionDeletionRuntime(d: ProductionDeletionDependencies) {
  const store = new FirestoreDeletionJobStore(d.db)
  const vectors = async (uid: string) => {
    for (const collection of await d.vectorCollections()) await deleteAccountVectors(collection, uid)
  }
  const cardGame = (uid: string) => deleteOwnedCardGameAnswers(d.db, uid, key => deleteCardGameMedia(d.s3, d.bucket, key))
  const actions = createDeletionActions({
    assertOperationsDrained: uid => assertAccountOperationsDrained(d.db, uid),
    markRevenueCat: async uid => { await markRevenueCatAccountDeleted(uid, d.revenueCatProjectID, d.revenueCatSecret) },
    deleteCardGame: cardGame,
    deleteFirestore: uid => deleteOwnedFirestoreData(d.db, uid, d.personaSuffix),
    deleteVectors: vectors,
    deleteMedia: uid => deletePrivateMedia(d.s3, d.bucket, uid),
    verifyFirestore: uid => verifyOwnedFirestoreDataAbsent(d.db, uid, d.personaSuffix),
    deleteIdentity: uid => deleteFirebaseIdentity(d.auth, uid),
  })
  const scheduler = createDeletionScheduler(store, actions, async now => {
    const due = await d.db.collection('accountDeletionJobs').where('nextAttemptMs', '<=', now).orderBy('nextAttemptMs').limit(100).get()
    return due.docs.filter(doc => doc.get('state') !== 'completed').map(doc => doc.id)
  })
  const router = createDeletionRouter(store, token => d.auth.verifyIdToken(token, true), Date.now, consumeDeletionProof)
  return {
    router,
    runOnce: () => scheduler.runOnce(),
    cleanupReceipts: () => cleanupExpiredReceipts(d.db, Date.now()),
    /** Check before registering route or accepting a request. */
    isReady: () => deletionRuntimeReadiness().ready && Boolean(d.bucket && d.revenueCatProjectID && d.revenueCatSecret),
  }
}
