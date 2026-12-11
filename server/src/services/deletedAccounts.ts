/** Accounts deleted by this process. A Firebase ID token stays valid for up to an hour after
 * its user is deleted, so the auth middleware rejects these uids from memory (no Firestore read). */
const TTL_MS = 60 * 60 * 1000
const deleted = new Map<string, number>()

export function markAccountDeleted(uid: string, now = Date.now()): void {
  for (const [key, expires] of deleted) if (expires <= now) deleted.delete(key)
  deleted.set(uid, now + TTL_MS)
}

export function isAccountDeleted(uid: string, now = Date.now()): boolean {
  const expires = deleted.get(uid)
  if (expires === undefined) return false
  if (expires <= now) { deleted.delete(uid); return false }
  return true
}
