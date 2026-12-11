import type { Firestore } from 'firebase-admin/firestore'
import type { S3Client } from '@aws-sdk/client-s3'
import { deleteOwnedFirestoreData } from './firestoreData'
import { deleteOwnedCardGameAnswers, scrubOwnedCardGameRooms } from './cardGameData'
import { deleteOwnedSoulImage } from './soulImageData'
import { deleteAccountVectors, deleteCardGameMedia, deletePrivateMedia, deleteSoulMedia, type AccountVectorCollection } from './storageAdapters'

export interface UserDataDeps {
  db: Firestore
  s3: S3Client
  bucket: string
  personaSuffix: string
  vectorCollections: () => Promise<AccountVectorCollection[]>
}

/** Remove one user's Firestore documents, vectors and S3 objects. Safe to run again after a failure. */
export function createUserDataDeleter(d: UserDataDeps): (uid: string) => Promise<void> {
  return async uid => {
    await deleteOwnedCardGameAnswers(d.db, uid, key => deleteCardGameMedia(d.s3, d.bucket, key))
    await deleteOwnedSoulImage(d.db, uid, key => deleteSoulMedia(d.s3, d.bucket, key))
    await scrubOwnedCardGameRooms(d.db, uid)
    await deleteOwnedFirestoreData(d.db, uid, d.personaSuffix)
    for (const collection of await d.vectorCollections()) await deleteAccountVectors(collection, uid)
    await deletePrivateMedia(d.s3, d.bucket, uid)
  }
}
