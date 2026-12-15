// The wrapped-key envelope used by key slots: { v: 1, iv, ct, tag }, AES-256-GCM
// with NO additional data and no `alg` field. Distinct from the field envelope.
// Byte compatible with the existing Argo clients' wrapped data key.

import { buf, fromBase64, isBase64, toBase64 } from './bytes.ts'
import { FormatError, KeyError } from './errors.ts'
import { systemRandom, type RandomSource } from './random.ts'

export interface WrappedKeyEnvelope {
  v: 1
  iv: string
  ct: string
  tag: string
}

const IV_BYTES = 12
const TAG_BYTES = 16

export function isWrappedKeyEnvelope(value: unknown): value is WrappedKeyEnvelope {
  if (!value || typeof value !== 'object') return false
  const e = value as Record<string, unknown>
  if (e.v !== 1 || !isBase64(e.iv) || !isBase64(e.ct) || !isBase64(e.tag)) return false
  return (
    fromBase64(e.iv).length === IV_BYTES &&
    fromBase64(e.tag).length === TAG_BYTES &&
    fromBase64(e.ct).length > 0
  )
}

export async function wrapKey(
  kek: CryptoKey,
  raw: Uint8Array,
  rng: RandomSource = systemRandom,
): Promise<WrappedKeyEnvelope> {
  const iv = rng(IV_BYTES)
  const joined = new Uint8Array(
    await crypto.subtle.encrypt({ name: 'AES-GCM', iv: buf(iv) }, kek, buf(raw)),
  )
  return {
    v: 1,
    iv: toBase64(iv),
    ct: toBase64(joined.subarray(0, joined.length - TAG_BYTES)),
    tag: toBase64(joined.subarray(joined.length - TAG_BYTES)),
  }
}

/** Open a key slot. Throws KeyError on a wrong key or a tampered slot. */
export async function unwrapKey(kek: CryptoKey, env: WrappedKeyEnvelope): Promise<Uint8Array> {
  if (!isWrappedKeyEnvelope(env)) throw new FormatError('Malformed wrapped-key envelope')
  const ct = fromBase64(env.ct)
  const tag = fromBase64(env.tag)
  const joined = new Uint8Array(ct.length + tag.length)
  joined.set(ct, 0)
  joined.set(tag, ct.length)
  try {
    return new Uint8Array(
      await crypto.subtle.decrypt({ name: 'AES-GCM', iv: buf(fromBase64(env.iv)) }, kek, joined),
    )
  } catch {
    throw new KeyError('Key slot does not open with this key')
  }
}
