import { clearSlotVerified } from '@/lib/crypto/keys/browserSlot'
import { clearDEK } from '@/lib/crypto/dek'

/** Remove what this browser holds for an account the server has finished deleting. */
export async function clearLocalAccountData(uid: string, signedInUid?: string): Promise<void> {
  await clearSlotVerified(uid)
  if (signedInUid === uid) clearDEK()
  window.localStorage.removeItem(`argo:ai-settings:${uid}`)
}
