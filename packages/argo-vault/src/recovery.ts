// Recovery code to key-encryption key. Constants are byte exact with the
// existing Argo clients and are pinned by the shared recovery vectors.

import { buf, utf8 } from './bytes.ts'

export const RECOVERY_KDF = 'HKDF-SHA256'
export const RECOVERY_SALT = 'luminalog-recovery-kek-salt-v1'
export const RECOVERY_INFO = 'luminalog-recovery-kek-v1'
/** Crockford base32: 32 symbols without the ambiguous I, L, O and U. */
export const RECOVERY_CODE_ALPHABET = '0123456789ABCDEFGHJKMNPQRSTVWXYZ'

/**
 * Normalize a typed code: upper-case, drop hyphens and whitespace, and map the
 * glyphs a person might type back to the canonical symbol (O to 0, I and L to
 * 1, U to V).
 */
export function normalizeRecoveryCode(code: string): string {
  let out = ''
  for (const ch of code.toUpperCase()) {
    if (ch === '-' || /\s/.test(ch)) continue
    if (ch === 'O') out += '0'
    else if (ch === 'I' || ch === 'L') out += '1'
    else if (ch === 'U') out += 'V'
    else out += ch
  }
  return out
}

/** The 32 raw KEK bytes: HKDF-SHA256 over the UTF-8 normalized code. */
export async function deriveRecoveryKekBytes(code: string): Promise<Uint8Array> {
  const ikm = await crypto.subtle.importKey('raw', buf(utf8(normalizeRecoveryCode(code))), 'HKDF', false, [
    'deriveBits',
  ])
  const bits = await crypto.subtle.deriveBits(
    { name: 'HKDF', hash: 'SHA-256', salt: buf(utf8(RECOVERY_SALT)), info: buf(utf8(RECOVERY_INFO)) },
    ikm,
    256,
  )
  return new Uint8Array(bits)
}

/** The recovery KEK as a non-extractable AES-GCM key. */
export async function deriveRecoveryKek(code: string): Promise<CryptoKey> {
  const bits = await deriveRecoveryKekBytes(code)
  return crypto.subtle.importKey('raw', buf(bits), 'AES-GCM', false, ['encrypt', 'decrypt'])
}
