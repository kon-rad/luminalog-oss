// The vault data key is the account's existing data key: the same 32 raw bytes,
// imported as a non-extractable AES-256-GCM key with encrypt and decrypt, which
// is exactly what `installDEK` in `lib/crypto/dek.ts` keeps for the session
// after the recovery code or this browser's slot unwrapped it. So there is
// nothing to unwrap a second time. Unlocking a vault on the web is: take the
// session key and prove it against the vault header's `keyCheck`.

import {
  readHeader,
  readVault,
  verifyKeyCheck,
  VaultError,
  type ObjectStore,
  type ReadOptions,
  type VaultHeader,
  type VaultSnapshot,
} from '@argo/vault'
import { getCachedDEK } from '@/lib/crypto/dek'

/** No data key is installed for this session (signed out, or not unlocked yet). */
export class VaultLockedError extends VaultError {
  constructor() {
    super('The journal is locked: no data key is installed for this session')
  }
}

/** The session data key, unverified. Throws VaultLockedError when the app is locked. */
export function sessionVaultKey(): CryptoKey {
  const key = getCachedDEK()
  if (!key) throw new VaultLockedError()
  return key
}

/**
 * The session data key, proven against this vault's header. Throws
 * VaultLockedError when locked and the codec's KeyError when the key belongs to
 * a different vault.
 */
export async function unlockVaultWithSessionKey(header: VaultHeader): Promise<CryptoKey> {
  const key = sessionVaultKey()
  await verifyKeyCheck(key, header)
  return key
}

/** Read the header, unlock with the session key and read the vault. */
export async function openSessionVault(
  store: ObjectStore,
  options: ReadOptions = {},
): Promise<{ dek: CryptoKey; snapshot: VaultSnapshot }> {
  const dek = await unlockVaultWithSessionKey(await readHeader(store))
  return { dek, snapshot: await readVault(store, dek, options) }
}
