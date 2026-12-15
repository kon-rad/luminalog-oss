// The field envelope: { v: 1, alg: "A256GCM", iv, ct, tag }, AES-256-GCM with
// a 12-byte nonce, a 16-byte tag and a context string as UTF-8 AAD. Byte
// compatible with the existing Argo web, iOS and server field ciphers: an
// envelope written by any of them opens here and the reverse.

import { buf, fromBase64, fromUtf8, isBase64, toBase64, utf8 } from './bytes.ts'
import { FormatError, IntegrityError } from './errors.ts'
import { systemRandom, type RandomSource } from './random.ts'

export interface FieldEnvelope {
  v: 1
  alg: 'A256GCM'
  iv: string
  ct: string
  tag: string
}

/** An envelope stored next to the AAD string it was sealed under. */
export interface SealedField {
  aad: string
  env: FieldEnvelope
}

const IV_BYTES = 12
const TAG_BYTES = 16

export function isFieldEnvelope(value: unknown): value is FieldEnvelope {
  if (!value || typeof value !== 'object') return false
  const v = value as Record<string, unknown>
  return v.v === 1 && v.alg === 'A256GCM' && isBase64(v.iv) && isBase64(v.ct) && isBase64(v.tag)
}

export function isSealedField(value: unknown): value is SealedField {
  if (!value || typeof value !== 'object') return false
  const v = value as Record<string, unknown>
  return typeof v.aad === 'string' && isFieldEnvelope(v.env)
}

/** Import 32 raw bytes as the AES-256-GCM data key. The bytes are the key: no KDF. */
export async function importDek(raw: Uint8Array): Promise<CryptoKey> {
  if (raw.length !== 32) throw new FormatError(`Expected a 32-byte key, got ${raw.length} bytes`)
  return crypto.subtle.importKey('raw', buf(raw), 'AES-GCM', false, ['encrypt', 'decrypt'])
}

export async function sealBytes(
  key: CryptoKey,
  plaintext: Uint8Array,
  aad: string,
  rng: RandomSource = systemRandom,
): Promise<FieldEnvelope> {
  const iv = rng(IV_BYTES)
  const joined = new Uint8Array(
    await crypto.subtle.encrypt(
      { name: 'AES-GCM', iv: buf(iv), additionalData: buf(utf8(aad)), tagLength: 128 },
      key,
      buf(plaintext),
    ),
  )
  return {
    v: 1,
    alg: 'A256GCM',
    iv: toBase64(iv),
    ct: toBase64(joined.subarray(0, joined.length - TAG_BYTES)),
    tag: toBase64(joined.subarray(joined.length - TAG_BYTES)),
  }
}

export async function openBytes(key: CryptoKey, env: FieldEnvelope, aad: string): Promise<Uint8Array> {
  if (!isFieldEnvelope(env)) throw new FormatError(`Not a field envelope (context ${aad})`)
  const iv = fromBase64(env.iv)
  const ct = fromBase64(env.ct)
  const tag = fromBase64(env.tag)
  if (iv.length !== IV_BYTES || tag.length !== TAG_BYTES) {
    throw new FormatError(`Bad nonce or tag length (context ${aad})`)
  }
  const joined = new Uint8Array(ct.length + tag.length)
  joined.set(ct, 0)
  joined.set(tag, ct.length)
  try {
    return new Uint8Array(
      await crypto.subtle.decrypt(
        { name: 'AES-GCM', iv: buf(iv), additionalData: buf(utf8(aad)), tagLength: 128 },
        key,
        joined,
      ),
    )
  } catch {
    throw new IntegrityError(`Envelope does not authenticate (context ${aad})`)
  }
}

/** Seal one string under `key` with `aad` as the GCM additional data. */
export async function sealField(
  key: CryptoKey,
  plaintext: string,
  aad: string,
  rng: RandomSource = systemRandom,
): Promise<FieldEnvelope> {
  return sealBytes(key, utf8(plaintext), aad, rng)
}

/** Open one envelope. Throws IntegrityError when the tag or AAD does not authenticate. */
export async function openField(key: CryptoKey, env: FieldEnvelope, aad: string): Promise<string> {
  return fromUtf8(await openBytes(key, env, aad))
}

/** Seal a string and keep the AAD beside the envelope, as records store it. */
export async function seal(
  key: CryptoKey,
  plaintext: string,
  aad: string,
  rng: RandomSource = systemRandom,
): Promise<SealedField> {
  return { aad, env: await sealField(key, plaintext, aad, rng) }
}

export async function open(key: CryptoKey, field: SealedField): Promise<string> {
  if (!isSealedField(field)) throw new FormatError('Not a sealed field')
  return openField(key, field.env, field.aad)
}

/** Serialize an envelope as a stored object (manifest, segment). */
export function envelopeToBytes(env: FieldEnvelope): Uint8Array {
  return utf8(JSON.stringify({ v: env.v, alg: env.alg, iv: env.iv, ct: env.ct, tag: env.tag }))
}

export function envelopeFromBytes(bytes: Uint8Array, what: string): FieldEnvelope {
  let parsed: unknown
  try {
    parsed = JSON.parse(fromUtf8(bytes))
  } catch {
    throw new FormatError(`${what} is not JSON`)
  }
  if (!isFieldEnvelope(parsed)) throw new FormatError(`${what} is not a field envelope`)
  return parsed
}
