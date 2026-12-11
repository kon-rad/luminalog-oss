import type { Firestore } from 'firebase-admin/firestore'

/** Remove only the user's own public answers, after a caller-supplied media
 * deletion function has deleted and independently verified the exact key. The
 * caller must first drain concurrent public uploads and answer writes. */
export async function deleteOwnedCardGameAnswers(
  db: Firestore, uid: string, deleteAndVerifyMediaKey: (key: string) => Promise<void>,
): Promise<void> {
  if (!uid || uid.includes('/')) throw new Error('Invalid account UID')
  const query = db.collectionGroup('answers').where('uid', '==', uid)
  // Re-scan rather than advance a cursor after deletion, so retries are safe.
  // Reject unexpected `answers` subcollections instead of touching shared data.
  for (let pageNumber = 0; pageNumber < 100; pageNumber++) {
    const page = await query.limit(100).get()
    if (page.empty) return
    for (const snapshot of page.docs) {
      const parts = snapshot.ref.path.split('/')
      if (parts.length !== 4 || parts[0] !== 'cardGameRooms' || parts[2] !== 'answers') {
        throw new Error('Unknown answer collection')
      }
      const room = parts[1], answer = parts[3]
      if (!/^[A-Z0-9]{6}$/.test(room) || !/^[A-Za-z0-9_-]+$/.test(answer)) throw new Error('Invalid answer identity')
      const key = snapshot.get('s3Key')
      const expectedPrefix = `public/cardgame/${room}/${answer}.`
      if (typeof key !== 'string' || !key.startsWith(expectedPrefix) || !/^[a-z0-9]+$/.test(key.slice(expectedPrefix.length))) {
        throw new Error('Invalid owned card-game media key')
      }
      // Reject shared keys rather than remove another participant's recording.
      // Writers must already be drained: this check is not a cross-store lock.
      const uses = await db.collectionGroup('answers').where('s3Key', '==', key).limit(2).get()
      if (uses.docs.some(doc => doc.ref.path !== snapshot.ref.path)) throw new Error('Card-game media key is shared')
      await deleteAndVerifyMediaKey(key)
      const roomRef = db.collection('cardGameRooms').doc(room)
      await db.runTransaction(async tx => {
        const [current, roomDoc] = await Promise.all([tx.get(snapshot.ref), tx.get(roomRef)])
        if (!current.exists) return
        // A changed owner/key means the already-read evidence is no longer valid.
        if (current.get('uid') !== uid || current.get('s3Key') !== key) throw new Error('Answer changed during deletion')
        tx.delete(snapshot.ref)
        if (roomDoc.exists) {
          const count = roomDoc.get('answerCount')
          if (typeof count === 'number' && Number.isFinite(count)) tx.update(roomRef, { answerCount: Math.max(0, count - 1) })
        }
      })
    }
  }
  if (!(await query.limit(1).get()).empty) throw new Error('Card-game cleanup page limit reached; retry')
}

/** Remove a deleted account's attribution without removing other participants. */
export function scrubCardGameRoom(data: Record<string, unknown>, uid: string): Record<string, unknown> | null {
  const patch: Record<string, unknown> = {}
  if (data.hostUid === uid) {
    patch.hostUid = null
    patch.hostName = 'Deleted user'
  }
  if (Array.isArray(data.players)) {
    const remaining = data.players.filter(player => !player || typeof player !== 'object' || player.uid !== uid)
    if (remaining.length !== data.players.length) patch.players = remaining
  }
  return Object.keys(patch).length ? patch : null
}

/** Guest room participant names are only linked by the UID embedded in each
 * room's players array, so scan pages rather than guessing names or identities. */
export async function scrubOwnedCardGameRooms(db: Firestore, uid: string): Promise<void> {
  if (!uid || uid.includes('/')) throw new Error('Invalid account UID')
  const { FieldPath } = await import('firebase-admin/firestore')
  let cursor: FirebaseFirestore.QueryDocumentSnapshot | undefined
  while (true) {
    let query = db.collection('cardGameRooms').orderBy(FieldPath.documentId()).limit(100)
    if (cursor) query = query.startAfter(cursor)
    const page = await query.get()
    for (const room of page.docs) {
      await db.runTransaction(async tx => {
        const current = await tx.get(room.ref)
        if (!current.exists) return
        const patch = scrubCardGameRoom(current.data() ?? {}, uid)
        if (patch) tx.update(room.ref, patch)
      })
    }
    if (page.docs.length < 100) break
    cursor = page.docs[page.docs.length - 1]
  }
}
