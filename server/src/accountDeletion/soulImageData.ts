import type { Firestore } from 'firebase-admin/firestore'

/** Remove the user's public soul image before deleting the user document.
 * Never remove a token image referenced by another user. The caller supplies
 * an exact-key, version-aware S3 deletion function and drains image writers. */
export async function deleteOwnedSoulImage(
  db: Firestore, uid: string, deleteAndVerifyExactKey: (key: string) => Promise<void>,
): Promise<void> {
  if (!uid || uid.includes('/')) throw new Error('Invalid account UID')
  const user = await db.collection('users').doc(uid).get()
  const tokenId = user.data()?.nft?.tokenId
  if (tokenId === undefined || tokenId === null || tokenId === '') return
  if (typeof tokenId !== 'string' || !/^\d+$/.test(tokenId)) throw new Error('Invalid soul token ID')
  const users = await db.collection('users').where('nft.tokenId', '==', tokenId).limit(2).get()
  if (users.docs.some(doc => doc.id !== uid)) throw new Error('Soul image is referenced by another account')
  await deleteAndVerifyExactKey(`soul/${tokenId}/hero.png`)
}
