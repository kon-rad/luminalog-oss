import { clearSlotVerified } from '@/lib/crypto/keys/browserSlot'
import { clearDEK } from '@/lib/crypto/dek'
import { auth } from '@/lib/firebase'

const PREFIX = 'argo:account-deletion-receipt:'
const RECEIPT = /^[A-Za-z0-9_-]{43}$/
const COMPLETE_PREFIX = 'argo:account-deletion-completed:'

export function deletionCleanupCompleted(uid: string): boolean {
  return window.localStorage.getItem(COMPLETE_PREFIX + uid) === 'true'
}

/** The receipt grants status access only. Browser storage remains exposed to XSS. */
export function saveDeletionReceipt(uid: string, receipt: unknown): void {
  if (!uid || typeof receipt !== 'string' || !RECEIPT.test(receipt)) throw new Error('Invalid deletion receipt')
  window.localStorage.setItem(PREFIX + uid, receipt)
}

/** Recover on page load, including after the Firebase account no longer exists. */
export async function recoverDeletionReceipts(signal?: AbortSignal): Promise<void> {
  const entries = Object.keys(window.localStorage).filter(k => k.startsWith(PREFIX)).map(key => ({
    key, uid: key.slice(PREFIX.length), receipt: window.localStorage.getItem(key),
  }))
  for (const { key, uid, receipt } of entries) {
    if (!uid || !receipt || !RECEIPT.test(receipt) || signal?.aborted) continue
    try {
      const response = await fetch('/api/account/deletion', { headers: { 'X-Deletion-Receipt': receipt }, cache: 'no-store', signal })
      if (!response.ok) continue
      const result = await response.json() as { status?: string }
      if (signal?.aborted || result.status !== 'completed') continue
      // Check the record is still identical after each await; a later request
      // must not have its receipt erased by this earlier polling response.
      if (window.localStorage.getItem(key) !== receipt) continue
      await clearSlotVerified(uid)
      if (window.localStorage.getItem(key) !== receipt) continue
      if (auth.currentUser?.uid === uid) clearDEK()
      window.localStorage.removeItem(`argo:ai-settings:${uid}`)
      window.localStorage.setItem(COMPLETE_PREFIX + uid, 'true')
      window.localStorage.removeItem(key)
      window.dispatchEvent(new CustomEvent('argo-account-deletion-complete', { detail: { uid } }))
    } catch {
      // Keep receipt and retry. Do not claim local cleanup succeeded.
    }
  }
}
