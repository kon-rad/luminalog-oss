import type { Firestore } from 'firebase-admin/firestore'

/** Bound cleanup work per tick; every expired receipt is denied by GET even
 * before this physical deletion runs. Never touch account deletion markers. */
export async function cleanupExpiredReceipts(db: Firestore, nowMs: number): Promise<number> {
  let deleted = 0
  for (let page = 0; page < 4; page++) {
    const snapshot = await db.collection('accountDeletionReceipts').where('expiresAtMs', '<=', nowMs).limit(100).get()
    if (snapshot.empty) return deleted
    const batch = db.batch()
    for (const doc of snapshot.docs) batch.delete(doc.ref)
    await batch.commit()
    deleted += snapshot.size
  }
  return deleted
}
