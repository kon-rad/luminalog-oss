// Reading and committing a vault through an ObjectStore.

import { bytesEqual, sha256Hex, utf8 } from './bytes.ts'
import { importDek } from './envelope.ts'
import {
  FormatError,
  IntegrityError,
  KeyError,
  MissingObjectError,
  PreconditionFailedError,
  RollbackError,
  TombstonedItemError,
  UnsupportedFormatVersionError,
  VaultError,
} from './errors.ts'
import {
  buildCheckpoint,
  buildHeader,
  buildManifest,
  buildPointer,
  buildSegment,
  encodeJson,
  FORMAT_VERSION,
  HEADER_KEY,
  manifestKey,
  MAX_SEGMENT_PLAINTEXT_BYTES,
  newCheckpointKey,
  newSegmentKey,
  openCheckpoint,
  openManifest,
  openPointer,
  openSegment,
  parseHeader,
  POINTER_KEY,
  verifyKeyCheck,
  type ManifestCheckpoint,
  type ManifestSegment,
  type VaultHeader,
  type VaultManifest,
  type VaultPointer,
} from './format.ts'
import { randomUuid, systemRandom, type RandomSource } from './random.ts'
import { isValidRef, parseRecord, type RecordDraft, type VaultRecord } from './records.ts'
import { deriveRecoveryKek } from './recovery.ts'
import {
  applyRecords,
  checkpointRecords,
  cloneState,
  countRecords,
  emptyState,
  refusalReason,
  type VaultState,
} from './resolve.ts'
import type { ObjectStore } from './store.ts'
import { unwrapKey, wrapKey, type WrappedKeyEnvelope } from './wrappedKey.ts'

/** Write a checkpoint once this many revisions have passed since the last one. */
export const CHECKPOINT_EVERY_REVISIONS = 200
/** Or once the listed segments pass this many stored bytes. */
export const CHECKPOINT_SEGMENT_BYTES = 8 * (1 << 20)

export interface VaultSnapshot {
  header: VaultHeader
  /** True when the vault declares a newer format version: reads work, commit refuses. */
  readOnly: boolean
  /** 0 for a vault with a header and no commit yet. */
  revision: number
  storageGeneration: number
  pointer: VaultPointer | null
  /** The etag read with the pointer; the next commit replaces the pointer only if it still matches. */
  pointerEtag: string | null
  manifest: VaultManifest | null
  state: VaultState
}

export interface LastSeen {
  revision: number
  storageGeneration?: number
  /** When given and the revision is unchanged, the manifest hash must be unchanged too. */
  manifestSha256?: string
}

export interface ReadOptions {
  /** The newest state this client already accepted. An older pointer is reported as a rollback. */
  lastSeen?: LastSeen
}

// --- Keys ---

/** Wrap raw data-key bytes under the KEK derived from a recovery code. */
export async function wrapDekForRecoveryCode(
  dekBytes: Uint8Array,
  recoveryCode: string,
  rng: RandomSource = systemRandom,
): Promise<WrappedKeyEnvelope> {
  return wrapKey(await deriveRecoveryKek(recoveryCode), dekBytes, rng)
}

/**
 * Unwrap the data key from the header's `recovery` slot and prove it against
 * `keyCheck`. Needs nothing but the header and the code.
 */
export async function unlockWithRecoveryCode(header: VaultHeader, recoveryCode: string): Promise<CryptoKey> {
  const slot = header.keySlots.recovery
  if (!slot) throw new KeyError('This vault has no recovery key slot')
  let raw: Uint8Array
  try {
    raw = await unwrapKey(await deriveRecoveryKek(recoveryCode), slot)
  } catch (err) {
    if (err instanceof KeyError) throw new KeyError('The recovery code does not open this vault')
    throw err
  }
  const dek = await importDek(raw)
  raw.fill(0)
  await verifyKeyCheck(dek, header)
  return dek
}

// --- Header ---

export async function readHeader(store: ObjectStore): Promise<VaultHeader> {
  const found = await store.get(HEADER_KEY)
  if (!found) throw new MissingObjectError(HEADER_KEY)
  return parseHeader(found.bytes)
}

export interface CreateVaultInput {
  vaultId?: string
  createdAtMs: number
  keySlots: Record<string, WrappedKeyEnvelope>
  rng?: RandomSource
}

/** Write the header of a new vault. Refuses when a header already exists. */
export async function createVault(store: ObjectStore, dek: CryptoKey, input: CreateVaultInput): Promise<VaultSnapshot> {
  const rng = input.rng ?? systemRandom
  const header = await buildHeader(
    dek,
    { vaultId: input.vaultId ?? randomUuid(rng), createdAtMs: input.createdAtMs, keySlots: input.keySlots },
    rng,
  )
  await store.put(HEADER_KEY, encodeJson(header), { ifNoneMatch: '*' })
  return emptySnapshot(header)
}

function emptySnapshot(header: VaultHeader): VaultSnapshot {
  return {
    header,
    readOnly: header.formatVersion > FORMAT_VERSION,
    revision: 0,
    storageGeneration: 0,
    pointer: null,
    pointerEtag: null,
    manifest: null,
    state: emptyState(),
  }
}

// --- Read ---

async function mustGet(store: ObjectStore, key: string): Promise<Uint8Array> {
  const found = await store.get(key)
  if (!found) throw new MissingObjectError(key)
  return found.bytes
}

/** Load the checkpoint and segments a manifest lists and resolve them. */
export async function loadManifestState(
  store: ObjectStore,
  dek: CryptoKey,
  manifest: VaultManifest,
): Promise<VaultState> {
  const state = emptyState()
  if (manifest.checkpoint) {
    const bytes = await mustGet(store, manifest.checkpoint.key)
    applyRecords(state, (await openCheckpoint(dek, bytes, manifest.vaultId, manifest.checkpoint)).records)
  }
  for (const entry of manifest.segments) {
    applyRecords(state, await openSegment(dek, await mustGet(store, entry.key), manifest.vaultId, entry))
  }
  return state
}

function sameCounts(a: Record<string, number>, b: Record<string, number>): boolean {
  const keys = new Set([...Object.keys(a), ...Object.keys(b)])
  for (const k of keys) if ((a[k] ?? 0) !== (b[k] ?? 0)) return false
  return true
}

/**
 * Read a vault: header, key check, pointer and seal, manifest, checkpoint,
 * listed segments, then the latest record per item. Every object is verified
 * against the hash its authenticated parent names before it is trusted.
 */
export async function readVault(store: ObjectStore, dek: CryptoKey, options: ReadOptions = {}): Promise<VaultSnapshot> {
  const header = await readHeader(store)
  await verifyKeyCheck(dek, header)
  try {
    return await readBody(store, dek, header, options)
  } catch (err) {
    // A newer format that this codec cannot follow is refused as a whole.
    if (
      header.formatVersion > FORMAT_VERSION &&
      (err instanceof FormatError || err instanceof IntegrityError) &&
      !(err instanceof RollbackError)
    ) {
      throw new UnsupportedFormatVersionError(
        `Format version ${header.formatVersion} is not readable by this version: ${err.message}`,
        header.formatVersion,
      )
    }
    throw err
  }
}

async function readBody(
  store: ObjectStore,
  dek: CryptoKey,
  header: VaultHeader,
  options: ReadOptions,
): Promise<VaultSnapshot> {
  const seen = options.lastSeen
  const stored = await store.get(POINTER_KEY)
  if (!stored) {
    if (seen && seen.revision > 0) {
      throw new RollbackError('The pointer is gone but a committed revision was seen before', seen.revision, 0)
    }
    return emptySnapshot(header)
  }
  const pointer = await openPointer(dek, stored.bytes, header)
  if (seen) {
    if (seen.storageGeneration !== undefined && pointer.storageGeneration < seen.storageGeneration) {
      throw new RollbackError('The pointer belongs to an older storage generation', seen.revision, pointer.revision)
    }
    const sameGeneration = seen.storageGeneration === undefined || seen.storageGeneration === pointer.storageGeneration
    if (sameGeneration && pointer.revision < seen.revision) {
      throw new RollbackError(
        `The pointer names revision ${pointer.revision}, older than revision ${seen.revision} seen before`,
        seen.revision,
        pointer.revision,
      )
    }
    if (
      sameGeneration &&
      pointer.revision === seen.revision &&
      seen.manifestSha256 !== undefined &&
      seen.manifestSha256 !== pointer.manifestSha256
    ) {
      throw new RollbackError('The pointer names a different manifest for a revision seen before', seen.revision, pointer.revision)
    }
  }
  const manifest = await openManifest(dek, await mustGet(store, pointer.manifestKey), {
    vaultId: header.vaultId,
    revision: pointer.revision,
    sha256: pointer.manifestSha256,
    formatVersion: header.formatVersion,
    storageGeneration: pointer.storageGeneration,
  })
  const state = await loadManifestState(store, dek, manifest)
  if (!sameCounts(countRecords(state), manifest.counts)) {
    throw new IntegrityError('Resolved record counts differ from the manifest counts')
  }
  return {
    header,
    readOnly: header.formatVersion > FORMAT_VERSION,
    revision: pointer.revision,
    storageGeneration: pointer.storageGeneration,
    pointer,
    pointerEtag: stored.etag,
    manifest,
    state,
  }
}

// --- Commit ---

export interface CommitInput {
  /** New and changed records. Commit assigns `rev`. */
  records: RecordDraft[]
  /** Stable across retries of the same change. */
  operationId: string
  deviceId: string
  committedAtMs: number
  /** Already encrypted media to store before the segment. Each key is written with If-None-Match: *. */
  objects?: { key: string; bytes: Uint8Array }[]
  /** Force a checkpoint of the base state. Default: the size and age policy decides. */
  checkpoint?: boolean
  /** Only read for the first commit of a vault. Default 1. */
  storageGeneration?: number
  rng?: RandomSource
}

export interface CommitConflict {
  reason: 'pointer-changed'
  /** 412 Precondition Failed, or 409 when a conflicting write was in flight. */
  httpStatus: 412 | 409
  baseRevision: number
  attemptedRevision: number
  /** Objects this attempt wrote that no pointer names. Safe to leave or collect later. */
  orphanedKeys: string[]
}

export type CommitResult =
  | { status: 'committed'; revision: number; snapshot: VaultSnapshot }
  | { status: 'conflict'; conflict: CommitConflict }

/** @internal Options the fixture generator uses to write records a correct client never writes. */
export interface UncheckedCommitOptions {
  skipTombstoneGuard?: boolean
  formatVersion?: number
}

/**
 * Commit one revision on top of `base`: new media, segment, checkpoint when
 * due, manifest, then a conditional replacement of the pointer. The pointer
 * write is the commit. When another writer replaced the pointer first, nothing
 * visible changes and a typed conflict is returned; re-read, rebase and retry
 * with a new revision and the same operationId.
 *
 * Refused before any write: a read-only (newer format) vault, an empty or
 * malformed batch, and a live record for a deleted item without "undelete".
 */
export async function commit(
  store: ObjectStore,
  dek: CryptoKey,
  base: VaultSnapshot,
  input: CommitInput,
): Promise<CommitResult> {
  return commitUnchecked(store, dek, base, input, {})
}

/** @internal */
export async function commitUnchecked(
  store: ObjectStore,
  dek: CryptoKey,
  base: VaultSnapshot,
  input: CommitInput,
  unchecked: UncheckedCommitOptions,
): Promise<CommitResult> {
  const rng = input.rng ?? systemRandom
  const header = base.header
  const formatVersion = unchecked.formatVersion ?? header.formatVersion

  // 1. Everything that can refuse does so here, before the first write.
  if (unchecked.formatVersion === undefined && (base.readOnly || header.formatVersion !== FORMAT_VERSION)) {
    throw new UnsupportedFormatVersionError(
      `This vault uses format version ${header.formatVersion}; this version writes only version ${FORMAT_VERSION}`,
      header.formatVersion,
    )
  }
  if (input.records.length === 0) throw new FormatError('A commit needs at least one record')
  const revision = base.revision + 1
  const storageGeneration = base.pointer ? base.storageGeneration : (input.storageGeneration ?? 1)
  const key = manifestKey(revision, input.operationId)
  const records: VaultRecord[] = []
  const ids = new Set<string>()
  for (const draft of input.records) {
    const record = parseRecord(JSON.parse(JSON.stringify({ ...draft, rev: revision })))
    if (ids.has(record.id)) throw new FormatError(`Record ${record.id} appears twice in one commit`)
    ids.add(record.id)
    if (!unchecked.skipTombstoneGuard && refusalReason(base.state, record) === 'tombstoned') {
      throw new TombstonedItemError(record.id)
    }
    records.push(record)
  }
  for (const object of input.objects ?? []) {
    if (!isValidRef(object.key)) throw new FormatError(`Object key ${object.key} is not a valid root-relative key`)
  }
  const groups = splitIntoSegments(records)
  let state = applyRecords(cloneState(base.state), records)

  // 2. New immutable objects. Each is a new key, written with If-None-Match: *.
  const written: string[] = []
  for (const object of input.objects ?? []) {
    await putNew(store, object.key, object.bytes)
    written.push(object.key)
  }

  let checkpoint: ManifestCheckpoint | null = base.manifest?.checkpoint ?? null
  let listed: ManifestSegment[] = base.manifest ? [...base.manifest.segments] : []
  if (base.revision > 0 && (input.checkpoint ?? checkpointDue(base))) {
    const checkpointKey = newCheckpointKey(base.revision, rng)
    const sealed = await buildCheckpoint(
      dek,
      { vaultId: header.vaultId, revision: base.revision, records: checkpointRecords(base.state) },
      rng,
    )
    await putNew(store, checkpointKey, sealed.bytes)
    written.push(checkpointKey)
    checkpoint = { revision: base.revision, key: checkpointKey, sha256: sealed.sha256 }
    listed = []
  }

  for (const group of groups) {
    const segmentKey = newSegmentKey(rng)
    const sealed = await buildSegment(dek, header.vaultId, segmentKey, group, rng)
    await putNew(store, segmentKey, sealed.bytes)
    written.push(segmentKey)
    listed.push({
      key: segmentKey,
      sha256: sealed.sha256,
      bytes: sealed.bytes.length,
      firstRevision: revision,
      lastRevision: revision,
    })
  }

  let manifest: VaultManifest = {
    formatVersion,
    vaultId: header.vaultId,
    storageGeneration,
    revision,
    previous: base.pointer ? { revision: base.revision, manifestSha256: base.pointer.manifestSha256 } : null,
    operationId: input.operationId,
    deviceId: input.deviceId,
    committedAtMs: input.committedAtMs,
    checkpoint,
    segments: listed,
    counts: countRecords(state),
  }
  const sealedManifest = await buildManifest(dek, manifest, rng)
  let manifestSha256 = sealedManifest.sha256
  try {
    await store.put(key, sealedManifest.bytes, { ifNoneMatch: '*' })
    written.push(key)
  } catch (err) {
    if (!(err instanceof PreconditionFailedError)) throw err
    // A retry of the same operation on the same base: reuse the manifest that
    // the earlier attempt stored, if it really is the same step.
    const existing = await mustGet(store, key)
    manifestSha256 = await sha256Hex(existing)
    const earlier = await openManifest(dek, existing, {
      vaultId: header.vaultId,
      revision,
      sha256: manifestSha256,
      formatVersion,
      storageGeneration,
    })
    if ((earlier.previous?.manifestSha256 ?? null) !== (manifest.previous?.manifestSha256 ?? null)) {
      throw new VaultError(`Manifest ${key} already exists for a different predecessor`)
    }
    manifest = earlier
    // The pointer must lead to the state the stored manifest describes, which
    // is the earlier attempt's records, not the ones this retry was given.
    state = await loadManifestState(store, dek, earlier)
  }

  // 3. The commit: replace the pointer only if it is still the one that was read.
  const pointer = await buildPointer(
    dek,
    { formatVersion, vaultId: header.vaultId, storageGeneration, revision, manifestKey: key, manifestSha256 },
    rng,
  )
  let etag: string
  try {
    const put = await store.put(
      POINTER_KEY,
      encodeJson(pointer),
      base.pointerEtag === null ? { ifNoneMatch: '*' } : { ifMatch: base.pointerEtag },
    )
    etag = put.etag
  } catch (err) {
    if (!(err instanceof PreconditionFailedError)) throw err
    return {
      status: 'conflict',
      conflict: {
        reason: 'pointer-changed',
        httpStatus: err.status,
        baseRevision: base.revision,
        attemptedRevision: revision,
        orphanedKeys: written,
      },
    }
  }
  return {
    status: 'committed',
    revision,
    snapshot: {
      header,
      readOnly: base.readOnly,
      revision,
      storageGeneration,
      pointer,
      pointerEtag: etag,
      manifest,
      state,
    },
  }
}

function checkpointDue(base: VaultSnapshot): boolean {
  if (!base.manifest) return false
  const since = base.revision - (base.manifest.checkpoint?.revision ?? 0)
  const bytes = base.manifest.segments.reduce((sum, s) => sum + s.bytes, 0)
  return since >= CHECKPOINT_EVERY_REVISIONS || bytes > CHECKPOINT_SEGMENT_BYTES
}

/** Put a new immutable object. An identical object already there (a retry) is fine. */
async function putNew(store: ObjectStore, key: string, bytes: Uint8Array): Promise<void> {
  try {
    await store.put(key, bytes, { ifNoneMatch: '*' })
  } catch (err) {
    if (!(err instanceof PreconditionFailedError)) throw err
    const existing = await store.get(key)
    if (!existing || !bytesEqual(existing.bytes, bytes)) {
      throw new VaultError(`Object ${key} already exists with different content`)
    }
  }
}

/** Greedy split so that each segment's plaintext stays within 1 MiB. */
function splitIntoSegments(records: VaultRecord[]): VaultRecord[][] {
  const overhead = utf8('{"records":[]}').length
  const groups: VaultRecord[][] = []
  let current: VaultRecord[] = []
  let size = overhead
  for (const record of records) {
    const bytes = utf8(JSON.stringify(record)).length
    if (overhead + bytes > MAX_SEGMENT_PLAINTEXT_BYTES) {
      throw new FormatError(`Record ${record.id} alone exceeds the 1 MiB segment limit`)
    }
    const extra = bytes + (current.length > 0 ? 1 : 0)
    if (size + extra > MAX_SEGMENT_PLAINTEXT_BYTES) {
      groups.push(current)
      current = []
      size = overhead
    }
    size += bytes + (current.length > 0 ? 1 : 0)
    current.push(record)
  }
  groups.push(current)
  return groups
}
