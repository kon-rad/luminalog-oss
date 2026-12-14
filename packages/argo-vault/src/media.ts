// The LLM1 chunked container used for media, thumbnails and checkpoints.
//
//   "LLM1" (4 bytes) | chunkSize UInt32 BE (4 bytes)
//   then per chunk:  blobLength UInt32 BE (4 bytes) | iv (12) | ciphertext | tag (16)
//
// AES-256-GCM, a fresh nonce per chunk, AAD = the zero-based chunk index as
// UInt32 BE. Each chunk holds chunkSize bytes of plaintext; the last one holds
// the remainder. Byte compatible with the existing Argo media cipher.
//
// The container authenticates chunk order but not the chunk count: removing
// trailing chunks leaves a container that still opens. Callers must compare the
// SHA-256 of the stored object with the value in an authenticated parent.

import { be32, buf, concat, fromUtf8, readBe32, utf8 } from './bytes.ts'
import { FormatError, IntegrityError } from './errors.ts'
import { systemRandom, type RandomSource } from './random.ts'

export const LLM1_MAGIC = 'LLM1'
export const LLM1_DEFAULT_CHUNK_SIZE = 1 << 20
const IV_BYTES = 12
const TAG_BYTES = 16

export async function encryptLLM1(
  key: CryptoKey,
  plaintext: Uint8Array,
  chunkSize: number = LLM1_DEFAULT_CHUNK_SIZE,
  rng: RandomSource = systemRandom,
): Promise<Uint8Array> {
  if (!Number.isInteger(chunkSize) || chunkSize < 1 || chunkSize > 0xffffffff) {
    throw new FormatError('Chunk size must be a positive UInt32')
  }
  const parts: Uint8Array[] = [utf8(LLM1_MAGIC), be32(chunkSize)]
  let index = 0
  for (let off = 0; off < plaintext.length; off += chunkSize) {
    const chunk = plaintext.subarray(off, Math.min(off + chunkSize, plaintext.length))
    const iv = rng(IV_BYTES)
    const ctTag = new Uint8Array(
      await crypto.subtle.encrypt(
        { name: 'AES-GCM', iv: buf(iv), additionalData: buf(be32(index)), tagLength: 128 },
        key,
        buf(chunk),
      ),
    )
    parts.push(be32(iv.length + ctTag.length), iv, ctTag)
    index++
  }
  return concat(parts)
}

export async function decryptLLM1(key: CryptoKey, container: Uint8Array): Promise<Uint8Array> {
  if (container.length < 8 || fromUtf8Safe(container.subarray(0, 4)) !== LLM1_MAGIC) {
    throw new FormatError('Not an LLM1 container')
  }
  let pos = 8
  let index = 0
  const chunks: Uint8Array[] = []
  while (pos < container.length) {
    if (pos + 4 > container.length) throw new FormatError('Truncated LLM1 chunk header')
    const len = readBe32(container, pos)
    pos += 4
    if (len < IV_BYTES + TAG_BYTES || pos + len > container.length) {
      throw new FormatError('Truncated LLM1 chunk')
    }
    const blob = container.subarray(pos, pos + len)
    pos += len
    try {
      chunks.push(
        new Uint8Array(
          await crypto.subtle.decrypt(
            {
              name: 'AES-GCM',
              iv: buf(blob.subarray(0, IV_BYTES)),
              additionalData: buf(be32(index)),
              tagLength: 128,
            },
            key,
            buf(blob.subarray(IV_BYTES)),
          ),
        ),
      )
    } catch {
      throw new IntegrityError(`LLM1 chunk ${index} does not authenticate`)
    }
    index++
  }
  return concat(chunks)
}

function fromUtf8Safe(bytes: Uint8Array): string {
  try {
    return fromUtf8(bytes)
  } catch {
    return ''
  }
}
