import type { Auth } from 'firebase-admin/auth'

/** Call only after every required deletion and verification step completed.
 * Firebase may already be absent after a worker crash, which is safe to retry. */
export async function deleteFirebaseIdentity(auth: Pick<Auth, 'deleteUser'>, uid: string): Promise<void> {
  if (!uid || uid.includes('/') || uid === '.' || uid === '..') throw new Error('Invalid account UID')
  try {
    await auth.deleteUser(uid)
  } catch (error) {
    if ((error as { code?: string }).code === 'auth/user-not-found') return
    throw error
  }
}
