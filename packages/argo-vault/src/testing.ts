// TEST SUPPORT ONLY. Nothing here may be used with real data.
//
// A seeded random source makes nonces and object names repeatable so the
// fixtures regenerate byte for byte. A repeated nonce under a real key breaks
// AES-GCM, which is why the seeded source exists only here and is never a
// default anywhere in the codec.

import type { RandomSource } from './random.ts'

export { commitUnchecked, type UncheckedCommitOptions } from './vault.ts'

/**
 * A deterministic byte stream from a text seed (xmur3 seeding, sfc32 output).
 * Not a cryptographic generator. For tests and fixtures only.
 */
export function seededRandom(seed: string): RandomSource {
  let h = 1779033703 ^ seed.length
  for (let i = 0; i < seed.length; i++) {
    h = Math.imul(h ^ seed.charCodeAt(i), 3432918353)
    h = (h << 13) | (h >>> 19)
  }
  const next32 = (): number => {
    h = Math.imul(h ^ (h >>> 16), 2246822507)
    h = Math.imul(h ^ (h >>> 13), 3266489909)
    return (h ^= h >>> 16) >>> 0
  }
  let a = next32()
  let b = next32()
  let c = next32()
  let d = next32()
  const word = (): number => {
    a >>>= 0
    b >>>= 0
    c >>>= 0
    d >>>= 0
    const t = (((a + b) | 0) + d) | 0
    d = (d + 1) | 0
    a = b ^ (b >>> 9)
    b = (c + (c << 3)) | 0
    c = (c << 21) | (c >>> 11)
    c = (c + t) | 0
    return t >>> 0
  }
  return (length) => {
    const out = new Uint8Array(length)
    for (let i = 0; i < length; i++) out[i] = word() & 0xff
    return out
  }
}

/** The fixture data key: the public test key of the shared recovery vectors. Never a real key. */
export const TEST_DEK_HEX = '000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f'

/** The fixture recovery code, from the same public vectors. Never a real code. */
export const TEST_RECOVERY_CODE = 'ABCD-2345-WXYZ-0000-1111-2222-3333-4444-5555-6666-7777-8888-9999'
