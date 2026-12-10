/** Serializes an Admin SDK write with account-deletion marker creation. */
export async function writeIfAccountActive(
  db: FirebaseFirestore.Firestore,
  uid: string,
  apply: (tx: FirebaseFirestore.Transaction) => void,
): Promise<boolean> {
  return db.runTransaction(async tx => {
    const marker = await tx.get(db.collection('accountDeletionMarkers').doc(uid))
    if (marker.exists) return false
    apply(tx)
    return true
  })
}
