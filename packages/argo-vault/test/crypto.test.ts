import { existsSync, readFileSync } from 'node:fs'
import { join } from 'node:path'
import { pathToFileURL } from 'node:url'
import { describe, expect, it } from 'vitest'
import {
  decryptLLM1,
  deriveRecoveryKek,
  deriveRecoveryKekBytes,
  encryptLLM1,
  FormatError,
  fromHex,
  importDek,
  IntegrityError,
  isFieldEnvelope,
  KeyError,
  normalizeRecoveryCode,
  openField,
  sealField,
  toHex,
  unwrapKey,
  wrapKey,
  type WrappedKeyEnvelope,
} from '../src/index.ts'
import { seededRandom } from '../src/testing.ts'
import { PACKAGE_ROOT, testDek } from './helpers.ts'

const WEB_CRYPTO = join(PACKAGE_ROOT, '..', '..', 'web', 'src', 'lib', 'crypto')
const haveWeb = existsSync(join(WEB_CRYPTO, 'envelope.ts'))
// A computed specifier keeps the web sources out of this package's typecheck.
const importWeb = (file: string): Promise<any> => import(/* @vite-ignore */ pathToFileURL(join(WEB_CRYPTO, file)).href)

describe('field envelope', () => {
  it('round trips and has the v1 shape', async () => {
    const dek = await testDek()
    const env = await sealField(dek, 'café \u{1F30A}', 'journals.content')
    expect(Object.keys(env)).toEqual(['v', 'alg', 'iv', 'ct', 'tag'])
    expect(env.v).toBe(1)
    expect(env.alg).toBe('A256GCM')
    expect(atob(env.iv)).toHaveLength(12)
    expect(atob(env.tag)).toHaveLength(16)
    expect(await openField(dek, env, 'journals.content')).toBe('café \u{1F30A}')
  })

  it('fails under another context string, another key, or a changed byte', async () => {
    const dek = await testDek()
    const env = await sealField(dek, 'secret', 'journals.title')
    await expect(openField(dek, env, 'journals.content')).rejects.toBeInstanceOf(IntegrityError)
    const other = await importDek(new Uint8Array(32).fill(9))
    await expect(openField(other, env, 'journals.title')).rejects.toBeInstanceOf(IntegrityError)
    const ct = atob(env.ct)
    const changed = { ...env, ct: btoa(String.fromCharCode(ct.charCodeAt(0) ^ 1) + ct.slice(1)) }
    await expect(openField(dek, changed, 'journals.title')).rejects.toBeInstanceOf(IntegrityError)
  })

  it('rejects malformed envelopes', async () => {
    const dek = await testDek()
    expect(isFieldEnvelope({ v: 2, alg: 'A256GCM', iv: '', ct: '', tag: '' })).toBe(false)
    expect(isFieldEnvelope({ v: 1, alg: 'other', iv: '', ct: '', tag: '' })).toBe(false)
    expect(isFieldEnvelope({ v: 1, alg: 'A256GCM', iv: 'AAAA' })).toBe(false)
    await expect(openField(dek, { v: 1, alg: 'A256GCM', iv: 'AAAA', ct: 'AAAA', tag: 'AAAA' }, 'x')).rejects.toBeInstanceOf(FormatError)
  })

  it('is deterministic under a seeded test random source', async () => {
    const dek = await testDek()
    const a = await sealField(dek, 'same', 'journals.title', seededRandom('s'))
    const b = await sealField(dek, 'same', 'journals.title', seededRandom('s'))
    const c = await sealField(dek, 'same', 'journals.title')
    expect(a).toEqual(b)
    expect(c.iv).not.toBe(a.iv)
  })
})

describe('LLM1 container', () => {
  it('round trips one chunk, many chunks and empty input', async () => {
    const dek = await testDek()
    const data = new Uint8Array(1000).map((_, i) => i & 0xff)
    for (const chunkSize of [1 << 20, 64, 1000, 999]) {
      const sealed = await encryptLLM1(dek, data, chunkSize)
      expect(new TextDecoder().decode(sealed.subarray(0, 4))).toBe('LLM1')
      expect(new DataView(sealed.buffer).getUint32(4, false)).toBe(chunkSize)
      expect(await decryptLLM1(dek, sealed)).toEqual(data)
    }
    const empty = await encryptLLM1(dek, new Uint8Array(0))
    expect(empty).toHaveLength(8)
    expect(await decryptLLM1(dek, empty)).toHaveLength(0)
  })

  it('fails on reordered chunks, a changed byte, a bad magic and truncation inside a chunk', async () => {
    const dek = await testDek()
    const sealed = await encryptLLM1(dek, new Uint8Array(128).fill(7), 64)
    const blob = 4 + 12 + 64 + 16
    const swapped = sealed.slice()
    swapped.set(sealed.subarray(8 + blob, 8 + 2 * blob), 8)
    swapped.set(sealed.subarray(8, 8 + blob), 8 + blob)
    await expect(decryptLLM1(dek, swapped)).rejects.toBeInstanceOf(IntegrityError)
    const flipped = sealed.slice()
    flipped[40] = flipped[40]! ^ 1
    await expect(decryptLLM1(dek, flipped)).rejects.toBeInstanceOf(IntegrityError)
    const magic = sealed.slice()
    magic[0] = 0x58
    await expect(decryptLLM1(dek, magic)).rejects.toBeInstanceOf(FormatError)
    await expect(decryptLLM1(dek, sealed.subarray(0, sealed.length - 5))).rejects.toBeInstanceOf(FormatError)
  })

  it('does not detect a dropped trailing chunk by itself, which is why parents record a SHA-256', async () => {
    const dek = await testDek()
    const sealed = await encryptLLM1(dek, new Uint8Array(128).fill(7), 64)
    const truncated = sealed.subarray(0, 8 + 4 + 12 + 64 + 16)
    expect(await decryptLLM1(dek, truncated)).toHaveLength(64)
  })
})

describe('legacy vectors from the existing web fixtures', () => {
  const vectorsPath = join(WEB_CRYPTO, 'keys', '__fixtures__', 'recovery-vectors.json')
  const cases: { code: string; normalized: string; kekHex: string; dekHex: string; envelope: WrappedKeyEnvelope }[] =
    existsSync(vectorsPath) ? JSON.parse(readFileSync(vectorsPath, 'utf8')).cases : []

  it.skipIf(cases.length === 0)('has the three pinned cases', () => {
    expect(cases).toHaveLength(3)
  })

  for (const [i, v] of cases.entries()) {
    it(`case ${i}: normalizes, derives the pinned KEK and opens the pinned key envelope`, async () => {
      expect(normalizeRecoveryCode(v.code)).toBe(v.normalized)
      expect(toHex(await deriveRecoveryKekBytes(v.code))).toBe(v.kekHex)
      expect(toHex(await unwrapKey(await deriveRecoveryKek(v.code), v.envelope))).toBe(v.dekHex)
    })
  }

  it('a wrong code does not open a key slot', async () => {
    const kek = await deriveRecoveryKek('ZZZZ-ZZZZ')
    const slot = await wrapKey(await deriveRecoveryKek('ABCD-2345'), fromHex('00'.repeat(32)))
    await expect(unwrapKey(kek, slot)).rejects.toBeInstanceOf(KeyError)
  })
})

describe.skipIf(!haveWeb)('byte compatibility with the existing web crypto sources', () => {
  it('field envelopes open in both directions', async () => {
    const web = await importWeb('envelope.ts')
    const dek = await testDek()
    const fromWeb = await web.encryptField(dek, 'written by the web client', 'journals.content')
    expect(await openField(dek, fromWeb, 'journals.content')).toBe('written by the web client')
    const fromCodec = await sealField(dek, 'written by the codec', 'messages.sources.3.snippet')
    expect(web.isEncryptedField(fromCodec)).toBe(true)
    expect(await web.decryptField(dek, fromCodec, 'messages.sources.3.snippet')).toBe('written by the codec')
  })

  it('LLM1 media opens in both directions', async () => {
    const web = await importWeb('mediaCipher.ts')
    const dek = await testDek()
    const data = new Uint8Array(300).map((_, i) => (i * 5) & 0xff)
    expect(await decryptLLM1(dek, await web.encryptMedia(dek, data, 128))).toEqual(data)
    expect(new Uint8Array(await web.decryptMedia(dek, await encryptLLM1(dek, data, 128)))).toEqual(data)
  })

  it('wrapped keys open in both directions', async () => {
    const web = await importWeb('wrappedKey.ts')
    const kek = await deriveRecoveryKek('ABCD-2345-WXYZ')
    const raw = new Uint8Array(32).map((_, i) => i)
    expect(await unwrapKey(kek, await web.wrap(kek, raw))).toEqual(raw)
    expect(new Uint8Array(await web.unwrap(kek, await wrapKey(kek, raw)))).toEqual(raw)
  })

  it('recovery normalization and KEK match the web implementation', async () => {
    const web = await importWeb('keys/recoveryCode.ts')
    const code = 'oilu-OILU 2345-abcd'
    expect(normalizeRecoveryCode(code)).toBe(web.normalize(code))
    const slot = await wrapKey(await web.deriveKEK(code), new Uint8Array(32).fill(3))
    expect(await unwrapKey(await deriveRecoveryKek(code), slot)).toEqual(new Uint8Array(32).fill(3))
  })
})
