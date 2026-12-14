// Every nonce, object name and generated ID in the codec comes from a
// RandomSource, so tests can substitute a seeded source and regenerate the
// fixtures byte for byte. Production callers never pass one.

import { toHex } from './bytes.ts'

export type RandomSource = (length: number) => Uint8Array

/** The platform CSPRNG. This is the default everywhere. */
export const systemRandom: RandomSource = (length) => crypto.getRandomValues(new Uint8Array(length))

export function randomHex(rng: RandomSource, bytes: number): string {
  return toHex(rng(bytes))
}

/** RFC 4122 version 4 UUID from 16 random bytes. */
export function randomUuid(rng: RandomSource = systemRandom): string {
  const b = rng(16)
  b[6] = (b[6]! & 0x0f) | 0x40
  b[8] = (b[8]! & 0x3f) | 0x80
  const h = toHex(b)
  return `${h.slice(0, 8)}-${h.slice(8, 12)}-${h.slice(12, 16)}-${h.slice(16, 20)}-${h.slice(20)}`
}
