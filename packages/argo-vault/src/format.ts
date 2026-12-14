// Vault objects: header, pointer, manifest, segment and checkpoint. Each has a
// build function (encode and seal) and an open function (verify and decode).

import { fromUtf8, sha256Hex, utf8 } from './bytes.ts'
import {
  envelopeFromBytes,
  envelopeToBytes,
  isFieldEnvelope,
  openField,
  sealBytes,
  sealField,
  type FieldEnvelope,
} from './envelope.ts'
import { FormatError, IntegrityError, KeyError, UnsupportedFormatVersionError } from './errors.ts'
import { decryptLLM1, encryptLLM1, LLM1_DEFAULT_CHUNK_SIZE } from './media.ts'
import { randomHex, systemRandom, type RandomSource } from './random.ts'
import { parseRecord, type VaultRecord } from './records.ts'
import {
  RECOVERY_CODE_ALPHABET,
  RECOVERY_INFO,
  RECOVERY_KDF,
  RECOVERY_SALT,
} from './recovery.ts'
import { isWrappedKeyEnvelope, type WrappedKeyEnvelope } from './wrappedKey.ts'

export const FORMAT_NAME = 'argo-vault'
export const FORMAT_VERSION = 1
export const RECORD_CIPHER = 'A256GCM-envelope-v1'
export const MEDIA_CIPHER = 'LLM1'

export const HEADER_KEY = 'vault/vault.json'
export const POINTER_KEY = 'vault/current'
export const MANIFEST_PREFIX = 'vault/manifests/'
export const SEGMENT_PREFIX = 'vault/segments/'
export const CHECKPOINT_PREFIX = 'vault/checkpoints/'
export const OBJECT_PREFIX = 'vault/objects/'

/** Largest plaintext a segment may hold. */
export const MAX_SEGMENT_PLAINTEXT_BYTES = 1 << 20

export const AAD_KEYCHECK = 'vault.v1.keycheck'
export const AAD_POINTER = 'vault.v1.pointer'
export function manifestAad(vaultId: string, revision: number): string {
  return `vault.v1.manifest|${vaultId}|${revision}`
}
export function segmentAad(vaultId: string, segmentKey: string): string {
  return `vault.v1.segment|${vaultId}|${segmentKey}`
}

const HEX64 = /^[0-9a-f]{64}$/
const OPERATION_ID = /^[A-Za-z0-9-]{1,64}$/
const VAULT_ID = /^[A-Za-z0-9-]{1,64}$/
const MANIFEST_KEY = /^vault\/manifests\/(\d{12})-([A-Za-z0-9-]{1,64})$/
const SEGMENT_KEY = /^vault\/segments\/([0-9a-f]{2})\/([0-9a-f]{32})$/
const CHECKPOINT_KEY = /^vault\/checkpoints\/(\d{12})-([0-9a-f]{32})$/

function pad12(revision: number): string {
  return String(revision).padStart(12, '0')
}

export function manifestKey(revision: number, operationId: string): string {
  if (!OPERATION_ID.test(operationId)) throw new FormatError('operationId must be 1 to 64 letters, digits or hyphens')
  return `${MANIFEST_PREFIX}${pad12(revision)}-${operationId}`
}

/** Prefix shared by every manifest object of one revision. */
export function manifestRevisionPrefix(revision: number): string {
  return `${MANIFEST_PREFIX}${pad12(revision)}-`
}

export function newSegmentKey(rng: RandomSource = systemRandom): string {
  const name = randomHex(rng, 16)
  return `${SEGMENT_PREFIX}${name.slice(0, 2)}/${name}`
}

export function newCheckpointKey(revision: number, rng: RandomSource = systemRandom): string {
  return `${CHECKPOINT_PREFIX}${pad12(revision)}-${randomHex(rng, 16)}`
}

/** A fresh key for new media or a thumbnail. */
export function newObjectKey(rng: RandomSource = systemRandom): string {
  const name = randomHex(rng, 16)
  return `${OBJECT_PREFIX}${name.slice(0, 2)}/${name}`
}

function isObject(value: unknown): value is Record<string, unknown> {
  return !!value && typeof value === 'object' && !Array.isArray(value)
}

function isRevision(value: unknown): value is number {
  return typeof value === 'number' && Number.isSafeInteger(value) && value >= 1 && value <= 999_999_999_999
}

function isPositiveInt(value: unknown): value is number {
  return typeof value === 'number' && Number.isSafeInteger(value) && value >= 1
}

function parseJson(bytes: Uint8Array, what: string): unknown {
  try {
    return JSON.parse(fromUtf8(bytes))
  } catch {
    throw new FormatError(`${what} is not valid UTF-8 JSON`)
  }
}

// --- Header ---

export interface VaultHeader {
  format: 'argo-vault'
  formatVersion: number
  vaultId: string
  createdAtMs: number
  ciphers: { record: string; media: string }
  recovery: { kdf: string; salt: string; info: string; codeAlphabet: string }
  keySlots: Record<string, WrappedKeyEnvelope>
  keyCheck: FieldEnvelope
}

export interface BuildHeaderInput {
  vaultId: string
  createdAtMs: number
  keySlots: Record<string, WrappedKeyEnvelope>
}

export async function buildHeader(
  dek: CryptoKey,
  input: BuildHeaderInput,
  rng: RandomSource = systemRandom,
): Promise<VaultHeader> {
  if (!VAULT_ID.test(input.vaultId)) throw new FormatError('vaultId must be 1 to 64 letters, digits or hyphens')
  return {
    format: FORMAT_NAME,
    formatVersion: FORMAT_VERSION,
    vaultId: input.vaultId,
    createdAtMs: input.createdAtMs,
    ciphers: { record: RECORD_CIPHER, media: MEDIA_CIPHER },
    recovery: { kdf: RECOVERY_KDF, salt: RECOVERY_SALT, info: RECOVERY_INFO, codeAlphabet: RECOVERY_CODE_ALPHABET },
    keySlots: input.keySlots,
    keyCheck: await sealField(dek, input.vaultId, AAD_KEYCHECK, rng),
  }
}

export function encodeJson(value: unknown): Uint8Array {
  return utf8(JSON.stringify(value, null, 2) + '\n')
}

/**
 * Decode and validate a header. A formatVersion above this codec's is accepted
 * here when the v1 layout still parses; the caller then opens the vault
 * read-only. A header that does not parse is refused.
 */
export function parseHeader(bytes: Uint8Array): VaultHeader {
  const h = parseJson(bytes, 'Header')
  if (!isObject(h) || h.format !== FORMAT_NAME) throw new FormatError('Not an argo-vault header')
  if (!isPositiveInt(h.formatVersion)) throw new FormatError('Header formatVersion must be a positive integer')
  const version = h.formatVersion
  const refuse = (why: string): never => {
    if (version > FORMAT_VERSION) {
      throw new UnsupportedFormatVersionError(`Format version ${version} is not readable by this version: ${why}`, version)
    }
    throw new FormatError(`Header: ${why}`)
  }
  if (typeof h.vaultId !== 'string' || !VAULT_ID.test(h.vaultId)) refuse('bad vaultId')
  if (typeof h.createdAtMs !== 'number') refuse('bad createdAtMs')
  if (!isObject(h.ciphers) || h.ciphers.record !== RECORD_CIPHER || h.ciphers.media !== MEDIA_CIPHER) {
    refuse('unknown ciphers')
  }
  const r = h.recovery
  if (
    !isObject(r) ||
    r.kdf !== RECOVERY_KDF ||
    r.salt !== RECOVERY_SALT ||
    r.info !== RECOVERY_INFO ||
    r.codeAlphabet !== RECOVERY_CODE_ALPHABET
  ) {
    refuse('unknown recovery parameters')
  }
  if (!isObject(h.keySlots)) refuse('keySlots must be an object')
  for (const [name, slot] of Object.entries(h.keySlots as Record<string, unknown>)) {
    if (!isWrappedKeyEnvelope(slot)) refuse(`key slot ${name} is malformed`)
  }
  if (!isFieldEnvelope(h.keyCheck)) refuse('keyCheck is not a field envelope')
  return h as unknown as VaultHeader
}

/** Prove `dek` is this vault's data key. Throws KeyError otherwise. */
export async function verifyKeyCheck(dek: CryptoKey, header: VaultHeader): Promise<void> {
  let opened: string
  try {
    opened = await openField(dek, header.keyCheck, AAD_KEYCHECK)
  } catch {
    throw new KeyError('This key does not open the vault')
  }
  if (opened !== header.vaultId) throw new IntegrityError('keyCheck does not name this vault')
}

// --- Pointer ---

export interface VaultPointer {
  format: 'argo-vault'
  formatVersion: number
  vaultId: string
  storageGeneration: number
  revision: number
  manifestKey: string
  manifestSha256: string
  seal: FieldEnvelope
}

export function pointerSealString(p: {
  vaultId: string
  storageGeneration: number
  revision: number
  manifestSha256: string
}): string {
  return `${p.vaultId}|${p.storageGeneration}|${p.revision}|${p.manifestSha256}`
}

export async function buildPointer(
  dek: CryptoKey,
  input: {
    formatVersion?: number
    vaultId: string
    storageGeneration: number
    revision: number
    manifestKey: string
    manifestSha256: string
  },
  rng: RandomSource = systemRandom,
): Promise<VaultPointer> {
  return {
    format: FORMAT_NAME,
    formatVersion: input.formatVersion ?? FORMAT_VERSION,
    vaultId: input.vaultId,
    storageGeneration: input.storageGeneration,
    revision: input.revision,
    manifestKey: input.manifestKey,
    manifestSha256: input.manifestSha256,
    seal: await sealField(dek, pointerSealString(input), AAD_POINTER, rng),
  }
}

/** Decode a pointer and verify its seal against the header's vault. */
export async function openPointer(dek: CryptoKey, bytes: Uint8Array, header: VaultHeader): Promise<VaultPointer> {
  const p = parseJson(bytes, 'Pointer')
  if (!isObject(p) || p.format !== FORMAT_NAME) throw new FormatError('Not an argo-vault pointer')
  if (!isPositiveInt(p.formatVersion)) throw new FormatError('Pointer formatVersion must be a positive integer')
  if (
    typeof p.vaultId !== 'string' ||
    !isPositiveInt(p.storageGeneration) ||
    !isRevision(p.revision) ||
    typeof p.manifestKey !== 'string' ||
    typeof p.manifestSha256 !== 'string' ||
    !HEX64.test(p.manifestSha256) ||
    !isFieldEnvelope(p.seal)
  ) {
    throw new FormatError('Pointer is malformed')
  }
  const pointer = p as unknown as VaultPointer
  let sealed: string
  try {
    sealed = await openField(dek, pointer.seal, AAD_POINTER)
  } catch {
    throw new IntegrityError('Pointer seal does not open')
  }
  if (sealed !== pointerSealString(pointer)) throw new IntegrityError('Pointer does not match its seal')
  if (pointer.vaultId !== header.vaultId) throw new IntegrityError('Pointer belongs to another vault')
  if (pointer.formatVersion !== header.formatVersion) {
    throw new IntegrityError('Pointer and header disagree on formatVersion')
  }
  const m = MANIFEST_KEY.exec(pointer.manifestKey)
  if (!m || Number(m[1]) !== pointer.revision) throw new IntegrityError('Pointer manifestKey does not match its revision')
  return pointer
}

// --- Manifest ---

export interface ManifestSegment {
  key: string
  sha256: string
  bytes: number
  firstRevision: number
  lastRevision: number
}

export interface ManifestCheckpoint {
  revision: number
  key: string
  sha256: string
}

export interface VaultManifest {
  formatVersion: number
  vaultId: string
  storageGeneration: number
  revision: number
  previous: { revision: number; manifestSha256: string } | null
  operationId: string
  deviceId: string
  committedAtMs: number
  checkpoint: ManifestCheckpoint | null
  segments: ManifestSegment[]
  counts: Record<string, number>
}

export interface SealedObject {
  bytes: Uint8Array
  sha256: string
}

export async function buildManifest(
  dek: CryptoKey,
  manifest: VaultManifest,
  rng: RandomSource = systemRandom,
): Promise<SealedObject> {
  validateManifest(manifest, manifest.formatVersion)
  const env = await sealField(dek, JSON.stringify(manifest), manifestAad(manifest.vaultId, manifest.revision), rng)
  const bytes = envelopeToBytes(env)
  return { bytes, sha256: await sha256Hex(bytes) }
}

function validateManifest(m: unknown, declaredVersion: number): asserts m is VaultManifest {
  const refuse = (why: string): never => {
    if (declaredVersion > FORMAT_VERSION) {
      throw new UnsupportedFormatVersionError(
        `Format version ${declaredVersion} is not readable by this version: manifest ${why}`,
        declaredVersion,
      )
    }
    throw new FormatError(`Manifest: ${why}`)
  }
  if (!isObject(m)) return refuse('is not an object')
  if (!isPositiveInt(m.formatVersion)) refuse('bad formatVersion')
  if (typeof m.vaultId !== 'string' || !isPositiveInt(m.storageGeneration) || !isRevision(m.revision)) {
    refuse('bad identity fields')
  }
  if (m.previous !== null) {
    const p = m.previous
    if (!isObject(p) || !isRevision(p.revision) || typeof p.manifestSha256 !== 'string' || !HEX64.test(p.manifestSha256)) {
      refuse('bad previous')
    }
  }
  if (typeof m.operationId !== 'string' || !OPERATION_ID.test(m.operationId)) refuse('bad operationId')
  if (typeof m.deviceId !== 'string' || typeof m.committedAtMs !== 'number') refuse('bad device or time')
  if (m.checkpoint !== null) {
    const c = m.checkpoint
    if (
      !isObject(c) ||
      !isRevision(c.revision) ||
      typeof c.key !== 'string' ||
      typeof c.sha256 !== 'string' ||
      !HEX64.test(c.sha256)
    ) {
      return refuse('bad checkpoint')
    }
    const k = CHECKPOINT_KEY.exec(c.key)
    if (!k || Number(k[1]) !== c.revision) refuse('checkpoint key does not match its revision')
  }
  if (!Array.isArray(m.segments)) return refuse('segments must be an array')
  for (const s of m.segments) {
    if (
      !isObject(s) ||
      typeof s.key !== 'string' ||
      !SEGMENT_KEY.test(s.key) ||
      typeof s.sha256 !== 'string' ||
      !HEX64.test(s.sha256) ||
      !isPositiveInt(s.bytes) ||
      !isRevision(s.firstRevision) ||
      !isRevision(s.lastRevision) ||
      s.firstRevision > s.lastRevision
    ) {
      refuse('bad segment entry')
    }
  }
  if (!isObject(m.counts) || !Object.values(m.counts).every((n) => typeof n === 'number' && Number.isSafeInteger(n) && n >= 0)) {
    refuse('bad counts')
  }
}

/**
 * Verify a manifest object against the hash and revision an authenticated
 * parent named for it, then decode it.
 */
export async function openManifest(
  dek: CryptoKey,
  bytes: Uint8Array,
  expected: { vaultId: string; revision: number; sha256: string; formatVersion: number; storageGeneration?: number },
): Promise<VaultManifest> {
  if ((await sha256Hex(bytes)) !== expected.sha256) {
    throw new IntegrityError(`Manifest revision ${expected.revision} does not match its recorded SHA-256`)
  }
  const env = envelopeFromBytes(bytes, 'Manifest')
  const text = await openField(dek, env, manifestAad(expected.vaultId, expected.revision))
  let parsed: unknown
  try {
    parsed = JSON.parse(text)
  } catch {
    throw new FormatError('Manifest plaintext is not JSON')
  }
  validateManifest(parsed, expected.formatVersion)
  const m = parsed
  if (m.vaultId !== expected.vaultId || m.revision !== expected.revision) {
    throw new IntegrityError('Manifest names another vault or revision')
  }
  if (m.formatVersion !== expected.formatVersion) {
    throw new IntegrityError('Manifest formatVersion differs from the header: possible downgrade')
  }
  if (expected.storageGeneration !== undefined && m.storageGeneration !== expected.storageGeneration) {
    throw new IntegrityError('Manifest storageGeneration differs from the pointer')
  }
  if (m.revision === 1 ? m.previous !== null : m.previous === null || m.previous.revision !== m.revision - 1) {
    throw new IntegrityError('Manifest previous link does not name the preceding revision')
  }
  if (m.checkpoint && m.checkpoint.revision >= m.revision) {
    throw new IntegrityError('Manifest checkpoint is not older than the manifest')
  }
  // Segments are newer than the checkpoint and in revision order. One revision
  // may span several segments, so equal revisions are allowed side by side.
  const covered = m.checkpoint ? m.checkpoint.revision : 0
  let last = 0
  for (const s of m.segments) {
    if (s.firstRevision <= covered || s.firstRevision < last || s.lastRevision > m.revision) {
      throw new IntegrityError('Manifest segments are out of order or outside the revision range')
    }
    last = s.lastRevision
  }
  return m
}

// --- Segment ---

export async function buildSegment(
  dek: CryptoKey,
  vaultId: string,
  key: string,
  records: readonly VaultRecord[],
  rng: RandomSource = systemRandom,
): Promise<SealedObject> {
  if (!SEGMENT_KEY.test(key)) throw new FormatError('Not a segment key')
  const plaintext = utf8(JSON.stringify({ records }))
  if (plaintext.length > MAX_SEGMENT_PLAINTEXT_BYTES) throw new FormatError('Segment plaintext exceeds 1 MiB')
  const bytes = envelopeToBytes(await sealBytes(dek, plaintext, segmentAad(vaultId, key), rng))
  return { bytes, sha256: await sha256Hex(bytes) }
}

export async function openSegment(
  dek: CryptoKey,
  bytes: Uint8Array,
  vaultId: string,
  entry: ManifestSegment,
): Promise<VaultRecord[]> {
  if (bytes.length !== entry.bytes || (await sha256Hex(bytes)) !== entry.sha256) {
    throw new IntegrityError(`Segment ${entry.key} does not match its recorded size and SHA-256`)
  }
  const env = envelopeFromBytes(bytes, 'Segment')
  const text = await openField(dek, env, segmentAad(vaultId, entry.key))
  if (utf8(text).length > MAX_SEGMENT_PLAINTEXT_BYTES) throw new FormatError('Segment plaintext exceeds 1 MiB')
  let parsed: unknown
  try {
    parsed = JSON.parse(text)
  } catch {
    throw new FormatError('Segment plaintext is not JSON')
  }
  if (!isObject(parsed) || !Array.isArray(parsed.records)) throw new FormatError('Segment has no records array')
  const records = parsed.records.map(parseRecord)
  for (const r of records) {
    if (r.rev < entry.firstRevision || r.rev > entry.lastRevision) {
      throw new IntegrityError(`Segment ${entry.key} holds a record outside its revision range`)
    }
  }
  return records
}

// --- Checkpoint ---

export interface VaultCheckpoint {
  vaultId: string
  revision: number
  records: VaultRecord[]
}

export async function buildCheckpoint(
  dek: CryptoKey,
  checkpoint: VaultCheckpoint,
  rng: RandomSource = systemRandom,
  chunkSize: number = LLM1_DEFAULT_CHUNK_SIZE,
): Promise<SealedObject> {
  const bytes = await encryptLLM1(dek, utf8(JSON.stringify(checkpoint)), chunkSize, rng)
  return { bytes, sha256: await sha256Hex(bytes) }
}

export async function openCheckpoint(
  dek: CryptoKey,
  bytes: Uint8Array,
  vaultId: string,
  entry: ManifestCheckpoint,
): Promise<VaultCheckpoint> {
  if ((await sha256Hex(bytes)) !== entry.sha256) {
    throw new IntegrityError(`Checkpoint ${entry.key} does not match its recorded SHA-256`)
  }
  const parsed = parseJson(await decryptLLM1(dek, bytes), 'Checkpoint')
  if (!isObject(parsed) || !Array.isArray(parsed.records)) throw new FormatError('Checkpoint has no records array')
  if (parsed.vaultId !== vaultId || parsed.revision !== entry.revision) {
    throw new IntegrityError('Checkpoint names another vault or revision')
  }
  const records = parsed.records.map(parseRecord)
  const seen = new Set<string>()
  for (const r of records) {
    if (r.rev > entry.revision) throw new IntegrityError('Checkpoint holds a record newer than itself')
    if (seen.has(r.id)) throw new IntegrityError(`Checkpoint holds ${r.id} twice`)
    seen.add(r.id)
  }
  return { vaultId, revision: entry.revision, records }
}
