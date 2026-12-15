import { mkdtemp, rm } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { afterEach, describe, expect, it } from 'vitest'
import {
  buildManifest,
  buildPointer,
  commit,
  conversationMessages,
  countRecords,
  createVault,
  encodeJson,
  FormatError,
  fromHex,
  HEADER_KEY,
  importDek,
  isValidRef,
  IntegrityError,
  KeyError,
  listEntries,
  liveRecords,
  manifestKey,
  MemoryObjectStore,
  open,
  openSegment,
  parseHeader,
  parseRecord,
  POINTER_KEY,
  PreconditionFailedError,
  readHeader,
  readVault,
  RollbackError,
  tombstones,
  TombstonedItemError,
  unlockWithRecoveryCode,
  UnsupportedFormatVersionError,
  verifyVault,
  wrapDekForRecoveryCode,
  type EntryRecord,
  type ObjectStore,
  type VaultSnapshot,
} from '../src/index.ts'
import { DirectoryObjectStore } from '../src/node/index.ts'
import { commitUnchecked, TEST_DEK_HEX, TEST_RECOVERY_CODE } from '../src/testing.ts'
import { entryDraft, flipByte, loadFixture, mutateText, testDek, tombstoneDraft } from './helpers.ts'

const temps: string[] = []
afterEach(async () => {
  for (const dir of temps.splice(0)) await rm(dir, { recursive: true, force: true })
})
async function tempDir(): Promise<string> {
  const dir = await mkdtemp(join(tmpdir(), 'argo-vault-test-'))
  temps.push(dir)
  return dir
}

async function newVault(store: ObjectStore): Promise<{ dek: CryptoKey; snapshot: VaultSnapshot }> {
  const dek = await testDek()
  const snapshot = await createVault(store, dek, {
    createdAtMs: 1_700_000_000_000,
    keySlots: { recovery: await wrapDekForRecoveryCode(fromHex(TEST_DEK_HEX), TEST_RECOVERY_CODE) },
  })
  return { dek, snapshot }
}

let op = 0
async function put(store: ObjectStore, dek: CryptoKey, base: VaultSnapshot, records: Parameters<typeof commit>[3]['records'], extra = {}) {
  const result = await commit(store, dek, base, {
    records,
    operationId: `op-${++op}`,
    deviceId: 'd-test',
    committedAtMs: 1_700_000_000_000 + op,
    ...extra,
  })
  if (result.status !== 'committed') throw new Error('unexpected conflict')
  return result.snapshot
}

describe.each([
  ['memory store', async () => new MemoryObjectStore() as ObjectStore],
  ['directory store', async () => new DirectoryObjectStore(await tempDir()) as ObjectStore],
])('round trip on a %s', (_name, makeStore) => {
  it('creates, commits, reads back and unlocks from the recovery code alone', async () => {
    const store = await makeStore()
    let { dek, snapshot } = await newVault(store)
    expect((await readVault(store, dek)).revision).toBe(0)

    snapshot = await put(store, dek, snapshot, [
      await entryDraft(dek, 'e1', 'First', 'first body'),
      await entryDraft(dek, 'e2', 'Second', 'second body'),
    ])
    snapshot = await put(store, dek, snapshot, [await entryDraft(dek, 'e1', 'First, edited', 'first body v2')])
    snapshot = await put(store, dek, snapshot, [tombstoneDraft('e2')], { checkpoint: true })
    snapshot = await put(store, dek, snapshot, [await entryDraft(dek, 'e3', 'Third', 'third body')])
    expect(snapshot.revision).toBe(4)

    // A fresh reader holds nothing but the store and the recovery code.
    const unlocked = await unlockWithRecoveryCode(await readHeader(store), TEST_RECOVERY_CODE.toLowerCase())
    const read = await readVault(store, unlocked)
    expect(read.revision).toBe(4)
    expect(read.manifest!.checkpoint!.revision).toBe(2)
    expect(read.manifest!.segments.map((s) => s.firstRevision)).toEqual([3, 4])
    expect(read.manifest!.previous!.manifestSha256).toMatch(/^[0-9a-f]{64}$/)
    expect(countRecords(read.state)).toEqual({ entry: 2, tombstone: 1 })
    expect(JSON.stringify([...read.state.latest])).toBe(JSON.stringify([...snapshot.state.latest]))
    const e1 = listEntries(read.state).find((e) => e.id === 'e1')!
    expect(e1.rev).toBe(2)
    expect(await open(unlocked, e1.fields.title!)).toBe('First, edited')

    const report = await verifyVault(store, unlocked)
    expect(report.problems).toEqual([])
    expect(report.ok).toBe(true)
    expect(report.chainVerified).toBe(4)
    expect(report.chainComplete).toBe(true)
  })

  it('honours If-None-Match and If-Match on put', async () => {
    const store = await makeStore()
    const a = new Uint8Array([1, 2, 3])
    const b = new Uint8Array([4, 5, 6])
    const first = await store.put('x/one', a, { ifNoneMatch: '*' })
    await expect(store.put('x/one', b, { ifNoneMatch: '*' })).rejects.toBeInstanceOf(PreconditionFailedError)
    await expect(store.put('x/one', b, { ifMatch: '"stale"' })).rejects.toBeInstanceOf(PreconditionFailedError)
    await expect(store.put('x/missing', b, { ifMatch: first.etag })).rejects.toBeInstanceOf(PreconditionFailedError)
    expect((await store.get('x/one'))!.bytes).toEqual(a)
    const second = await store.put('x/one', b, { ifMatch: first.etag })
    expect(second.etag).not.toBe(first.etag)
    expect((await store.get('x/one'))!.etag).toBe(second.etag)
    expect(await store.get('x/none')).toBeNull()
    expect(await store.list('x/')).toEqual(['x/one'])
    expect(await store.list('x/on')).toEqual(['x/one'])
    expect(await store.list('y/')).toEqual([])
  })

  it('returns a typed conflict when another writer replaced the pointer first', async () => {
    const store = await makeStore()
    const { dek, snapshot: empty } = await newVault(store)
    const base = await put(store, dek, empty, [await entryDraft(dek, 'e1', 'One', 'one')])
    // Two devices read the same head.
    const deviceA = await readVault(store, dek)
    const deviceB = await readVault(store, dek)
    const won = await commit(store, dek, deviceA, {
      records: [await entryDraft(dek, 'a', 'From A', 'a')],
      operationId: 'op-a',
      deviceId: 'd-a',
      committedAtMs: 1,
    })
    expect(won.status).toBe('committed')
    const lost = await commit(store, dek, deviceB, {
      records: [await entryDraft(dek, 'b', 'From B', 'b')],
      operationId: 'op-b',
      deviceId: 'd-b',
      committedAtMs: 2,
    })
    expect(lost.status).toBe('conflict')
    if (lost.status !== 'conflict') return
    expect(lost.conflict).toMatchObject({ reason: 'pointer-changed', httpStatus: 412, baseRevision: base.revision, attemptedRevision: 2 })
    expect(lost.conflict.orphanedKeys.length).toBe(2)

    // The winner's revision is intact, and the loser can rebase and retry with the same operation id.
    const head = await readVault(store, dek)
    expect(head.revision).toBe(2)
    expect(head.manifest!.operationId).toBe('op-a')
    const retried = await commit(store, dek, head, {
      records: [await entryDraft(dek, 'b', 'From B', 'b')],
      operationId: 'op-b',
      deviceId: 'd-b',
      committedAtMs: 3,
    })
    expect(retried.status).toBe('committed')
    const final = await readVault(store, dek)
    expect(listEntries(final.state).map((e) => e.id).sort()).toEqual(['a', 'b', 'e1'])
    expect((await verifyVault(store, dek)).ok).toBe(true)
  })
})

describe('first commit and retries', () => {
  it('the first pointer write uses If-None-Match, so two first commits cannot both win', async () => {
    const store = new MemoryObjectStore()
    const { dek, snapshot } = await newVault(store)
    const one = await commit(store, dek, snapshot, { records: [await entryDraft(dek, 'e1', 'a', 'a')], operationId: 'op-x', deviceId: 'd', committedAtMs: 1 })
    const two = await commit(store, dek, snapshot, { records: [await entryDraft(dek, 'e2', 'b', 'b')], operationId: 'op-y', deviceId: 'd', committedAtMs: 1 })
    expect(one.status).toBe('committed')
    expect(two.status).toBe('conflict')
  })

  it('creating a vault twice in one place is refused', async () => {
    const store = new MemoryObjectStore()
    await newVault(store)
    await expect(newVault(store)).rejects.toBeInstanceOf(PreconditionFailedError)
  })

  it('retrying an operation whose manifest was stored but whose pointer write never happened commits once', async () => {
    const inner = new MemoryObjectStore()
    const { dek, snapshot } = await newVault(inner)
    let failPointer = true
    const flaky: ObjectStore = {
      get: (k) => inner.get(k),
      list: (p) => inner.list(p),
      put: async (k, b, c) => {
        if (k === POINTER_KEY && failPointer) throw new Error('network dropped')
        return inner.put(k, b, c)
      },
    }
    const input = { records: [await entryDraft(dek, 'e1', 'a', 'a')], operationId: 'op-retry', deviceId: 'd', committedAtMs: 1 }
    await expect(commit(flaky, dek, snapshot, input)).rejects.toThrow('network dropped')
    expect((await readVault(inner, dek)).revision).toBe(0)
    failPointer = false
    const again = await commit(flaky, dek, snapshot, input)
    expect(again.status).toBe('committed')
    const read = await readVault(inner, dek)
    expect(read.revision).toBe(1)
    expect(await inner.list('vault/manifests/')).toHaveLength(1)
    expect((await verifyVault(inner, dek)).ok).toBe(true)
  })

  it('a retry that reuses the stored manifest returns the state that manifest describes, not its own records', async () => {
    const inner = new MemoryObjectStore()
    const { dek, snapshot } = await newVault(inner)
    let failPointer = true
    const flaky: ObjectStore = {
      get: (k) => inner.get(k),
      list: (p) => inner.list(p),
      put: async (k, b, c) => {
        if (k === POINTER_KEY && failPointer) throw new Error('network dropped')
        return inner.put(k, b, c)
      },
    }
    const base = { operationId: 'op-retry', deviceId: 'd', committedAtMs: 1 }
    const first = await entryDraft(dek, 'e1', 'first attempt', 'a')
    await expect(commit(flaky, dek, snapshot, { ...base, records: [first] })).rejects.toThrow('network dropped')
    failPointer = false
    // The retry carries the entry sealed again, and one record the first attempt did not have.
    const again = await commit(flaky, dek, snapshot, {
      ...base,
      records: [await entryDraft(dek, 'e1', 'second attempt', 'b'), await entryDraft(dek, 'e2', 'only in the retry', 'c')],
    })
    if (again.status !== 'committed') throw new Error('expected a commit')
    const read = await readVault(inner, dek)
    expect(read.revision).toBe(1)
    // What the caller holds is what any reader of the vault sees.
    expect(liveRecords(again.snapshot.state)).toEqual(liveRecords(read.state))
    expect(countRecords(again.snapshot.state)).toEqual(again.snapshot.manifest!.counts)
    const entries = listEntries(again.snapshot.state)
    expect(entries.map((e) => e.id)).toEqual(['e1'])
    expect(await open(dek, entries[0]!.fields.title!)).toBe('first attempt')
    // The next commit on that snapshot builds on the stored state.
    const next = await put(inner, dek, again.snapshot, [await entryDraft(dek, 'e3', 'next', 'd')])
    expect(listEntries((await readVault(inner, dek)).state).map((e) => e.id).sort()).toEqual(['e1', 'e3'])
    expect(countRecords(next.state)).toEqual(next.manifest!.counts)
    expect((await verifyVault(inner, dek)).ok).toBe(true)
  })

  it('splits a large commit across segments of at most 1 MiB and refuses an oversized record', async () => {
    const store = new MemoryObjectStore()
    const { dek, snapshot } = await newVault(store)
    const big = 'x'.repeat(300_000)
    const records = []
    for (let i = 0; i < 4; i++) records.push(await entryDraft(dek, `big-${i}`, 't', big))
    const after = await put(store, dek, snapshot, records)
    expect(after.manifest!.segments.length).toBeGreaterThan(1)
    expect(listEntries((await readVault(store, dek)).state)).toHaveLength(4)
    const writes = store.writes
    await expect(put(store, dek, after, [await entryDraft(dek, 'huge', 't', 'y'.repeat(900_000))])).rejects.toBeInstanceOf(FormatError)
    expect(store.writes).toBe(writes)
  })

  it('rejects malformed batches before any write', async () => {
    const store = new MemoryObjectStore()
    const { dek, snapshot } = await newVault(store)
    const writes = store.writes
    const e = await entryDraft(dek, 'e1', 'a', 'a')
    await expect(put(store, dek, snapshot, [])).rejects.toBeInstanceOf(FormatError)
    await expect(put(store, dek, snapshot, [e, e])).rejects.toBeInstanceOf(FormatError)
    const escaping = await entryDraft(dek, 'e2', 'a', 'a', undefined, {
      attachments: [{ role: 'original', kind: 'image', ref: '../outside.jpg', cipher: 'LLM1', sha256: null, bytes: null, durationSec: null, width: null, height: null, thumbnailRef: null }],
    })
    await expect(put(store, dek, snapshot, [escaping])).rejects.toBeInstanceOf(FormatError)
    const aliasing = await entryDraft(dek, 'e3', 'a', 'a', undefined, {
      attachments: [{ role: 'original', kind: 'image', ref: 'vault/current', cipher: 'LLM1', sha256: null, bytes: null, durationSec: null, width: null, height: null, thumbnailRef: null }],
    })
    await expect(put(store, dek, snapshot, [aliasing])).rejects.toBeInstanceOf(FormatError)
    expect(store.writes).toBe(writes)
  })
})

describe('tombstones', () => {
  it('commit refuses to write a live record over a deletion without undelete, before any write', async () => {
    const store = new MemoryObjectStore()
    let { dek, snapshot } = await newVault(store)
    snapshot = await put(store, dek, snapshot, [await entryDraft(dek, 'e1', 'One', 'one')])
    snapshot = await put(store, dek, snapshot, [tombstoneDraft('e1')])
    const writes = store.writes
    await expect(put(store, dek, snapshot, [await entryDraft(dek, 'e1', 'Back', 'back')])).rejects.toBeInstanceOf(TombstonedItemError)
    expect(store.writes).toBe(writes)
    expect(liveRecords((await readVault(store, dek)).state)).toEqual([])
  })

  it('a reader ignores a record written over a deletion by a faulty client, with or without a checkpoint', async () => {
    const store = new MemoryObjectStore()
    let { dek, snapshot } = await newVault(store)
    snapshot = await put(store, dek, snapshot, [await entryDraft(dek, 'e1', 'One', 'one')])
    snapshot = await put(store, dek, snapshot, [tombstoneDraft('e1')])
    for (const checkpoint of [false, true, false]) {
      const forced = await commitUnchecked(
        store,
        dek,
        snapshot,
        { records: [await entryDraft(dek, 'e1', 'Zombie', 'zombie')], operationId: `op-z-${snapshot.revision}`, deviceId: 'd-bad', committedAtMs: 5, checkpoint },
        { skipTombstoneGuard: true },
      )
      if (forced.status !== 'committed') throw new Error('unexpected conflict')
      snapshot = forced.snapshot
      const read = await readVault(store, dek)
      expect(liveRecords(read.state)).toEqual([])
      expect(tombstones(read.state).map((t) => t.id)).toEqual(['e1'])
      expect(countRecords(read.state)).toEqual({ tombstone: 1 })
    }
    const read = await readVault(store, dek)
    expect(read.state.ignored.every((i) => i.id === 'e1' && i.reason === 'tombstoned')).toBe(true)
    expect((await verifyVault(store, dek)).ok).toBe(true)
  })

  it('an explicit undelete with a higher revision restores the item, and later edits need no flag', async () => {
    const store = new MemoryObjectStore()
    let { dek, snapshot } = await newVault(store)
    snapshot = await put(store, dek, snapshot, [await entryDraft(dek, 'e1', 'One', 'one')])
    snapshot = await put(store, dek, snapshot, [tombstoneDraft('e1')])
    snapshot = await put(store, dek, snapshot, [await entryDraft(dek, 'e1', 'Restored', 'restored', undefined, { undelete: true })])
    snapshot = await put(store, dek, snapshot, [await entryDraft(dek, 'e1', 'Edited after restore', 'x')], { checkpoint: true })
    snapshot = await put(store, dek, snapshot, [await entryDraft(dek, 'e2', 'Other', 'y')])
    const read = await readVault(store, dek)
    expect(tombstones(read.state)).toEqual([])
    const e1 = listEntries(read.state).find((e) => e.id === 'e1') as EntryRecord
    expect(await open(dek, e1.fields.title!)).toBe('Edited after restore')
    expect((await verifyVault(store, dek)).ok).toBe(true)
  })

  it('deleting a conversation hides its message batches', async () => {
    const store = await loadFixture('main')
    const dek = await testDek()
    let snapshot = await readVault(store, dek)
    expect(conversationMessages(snapshot.state, 'conv-mixed')).toHaveLength(55)
    snapshot = await put(store, dek, snapshot, [{ t: 'tombstone', id: 'conv-mixed', itemType: 'conversation', deletedAtMs: 1, releasedRefs: ['voice/call-0001.wav'] }])
    const read = await readVault(store, dek)
    expect(conversationMessages(read.state, 'conv-mixed')).toEqual([])
    expect(liveRecords(read.state).some((r) => r.t === 'messages' || r.t === 'chunkmap')).toBe(false)
  })
})

describe('tampering', () => {
  it('a pointer changed in any field fails its seal', async () => {
    const dek = await testDek()
    for (const edit of [
      (t: string) => t.replace('"revision": 5', '"revision": 6'),
      (t: string) => t.replace('"storageGeneration": 1', '"storageGeneration": 2'),
      (t: string) => t.replace(/"manifestSha256": "(.)/, (_m, c) => `"manifestSha256": "${c === '0' ? '1' : '0'}`),
      (t: string) => t.replace('0f6c9a0e', '0f6c9a0f'),
    ]) {
      const store = await loadFixture('main')
      const before = new TextDecoder().decode((await store.get(POINTER_KEY))!.bytes)
      await mutateText(store, POINTER_KEY, edit)
      expect(new TextDecoder().decode((await store.get(POINTER_KEY))!.bytes)).not.toBe(before)
      await expect(readVault(store, dek)).rejects.toBeInstanceOf(IntegrityError)
      expect((await verifyVault(store, dek)).ok).toBe(false)
    }
  })

  it('a pointer whose seal is replaced or redirected fails', async () => {
    const dek = await testDek()
    const store = await loadFixture('main')
    // Point at the older, valid manifest of revision 4 while keeping the revision 5 seal.
    const pointer = JSON.parse(new TextDecoder().decode((await store.get(POINTER_KEY))!.bytes))
    pointer.manifestKey = 'vault/manifests/000000000004-op-0004'
    await store.put(POINTER_KEY, new TextEncoder().encode(JSON.stringify(pointer)))
    await expect(readVault(store, dek)).rejects.toBeInstanceOf(IntegrityError)
    // A flipped byte in the middle of the pointer object, where it changes a value.
    const other = await loadFixture('main')
    await flipByte(other, POINTER_KEY)
    await expect(readVault(other, dek)).rejects.toThrow()
  })

  it('the pointer is plain JSON: a rewrite that keeps the sealed values is not detected', async () => {
    const dek = await testDek()
    const store = await loadFixture('main')
    const expected = await readVault(store, dek)
    const pointer = JSON.parse(new TextDecoder().decode((await store.get(POINTER_KEY))!.bytes)) as Record<string, unknown>
    // Other whitespace, another member order and a member this version does not know.
    const rewritten = JSON.stringify({ note: 'unknown member', ...Object.fromEntries(Object.entries(pointer).reverse()) }, null, 4)
    await store.put(POINTER_KEY, new TextEncoder().encode(rewritten + '\n'))
    const read = await readVault(store, dek)
    expect(read.revision).toBe(expected.revision)
    expect(read.pointer!.manifestSha256).toBe(expected.pointer!.manifestSha256)
    expect((await verifyVault(store, dek)).ok).toBe(true)
  })

  it('a reference is at most 1024 characters and is never the bare key "vault"', () => {
    expect(isValidRef('a'.repeat(1024))).toBe(true)
    expect(isValidRef('a'.repeat(1025))).toBe(false)
    expect(isValidRef('vault')).toBe(false)
    expect(isValidRef('vault/current')).toBe(false)
    expect(isValidRef('vault/objects/ab/abcd')).toBe(true)
    expect(isValidRef('vaults/x')).toBe(true)
  })

  it('an entry needs prompts, meta, attachments and links, and a message needs sources and attachments', async () => {
    const dek = await testDek()
    const entry = { ...(await entryDraft(dek, 'e1', 't', 'c')), rev: 1 } as Record<string, unknown>
    expect(() => parseRecord(entry)).not.toThrow()
    for (const member of ['fields', 'prompts', 'meta', 'attachments', 'links']) {
      const without = { ...entry }
      delete without[member]
      expect(() => parseRecord(without), member).toThrow(FormatError)
    }
    const text = entry.fields && (entry.fields as Record<string, unknown>).title
    const message = { id: 'm1', author: 'user', atMs: 1, text, sources: [], attachments: [] } as Record<string, unknown>
    const batch = (m: Record<string, unknown>) => ({ t: 'messages', id: 'c1#000000', rev: 1, conversationId: 'c1', batch: 0, messages: [m] })
    expect(() => parseRecord(batch(message))).not.toThrow()
    for (const member of ['sources', 'attachments']) {
      const without = { ...message }
      delete without[member]
      expect(() => parseRecord(batch(without)), member).toThrow(FormatError)
    }
  })

  it('a changed manifest fails, and so does a manifest swapped for an older one', async () => {
    const dek = await testDek()
    const store = await loadFixture('main')
    await flipByte(store, 'vault/manifests/000000000005-op-0005')
    await expect(readVault(store, dek)).rejects.toBeInstanceOf(IntegrityError)

    const swapped = await loadFixture('main')
    const older = (await swapped.get('vault/manifests/000000000004-op-0004'))!.bytes
    await swapped.put('vault/manifests/000000000005-op-0005', older)
    await expect(readVault(swapped, dek)).rejects.toBeInstanceOf(IntegrityError)
  })

  it('a changed, swapped or missing segment fails', async () => {
    const dek = await testDek()
    const clean = await readVault(await loadFixture('main'), dek)
    const [first, second] = clean.manifest!.segments
    const store = await loadFixture('main')
    await flipByte(store, second!.key)
    await expect(readVault(store, dek)).rejects.toBeInstanceOf(IntegrityError)

    const swapped = await loadFixture('main')
    await swapped.put(second!.key, (await swapped.get(first!.key))!.bytes)
    await expect(readVault(swapped, dek)).rejects.toBeInstanceOf(IntegrityError)

    // Even with matching size and hash, a segment only opens under its own key.
    const bytes = (await swapped.get(first!.key))!.bytes
    await expect(openSegment(dek, bytes, clean.header.vaultId, { ...first!, key: second!.key })).rejects.toBeInstanceOf(IntegrityError)
    await expect(openSegment(dek, bytes, 'another-vault', first!)).rejects.toBeInstanceOf(IntegrityError)
    expect(await openSegment(dek, bytes, clean.header.vaultId, first!)).not.toHaveLength(0)
  })

  it('a changed checkpoint fails', async () => {
    const dek = await testDek()
    const store = await loadFixture('main')
    const clean = await readVault(store, dek)
    await flipByte(store, clean.manifest!.checkpoint!.key)
    await expect(readVault(store, dek)).rejects.toBeInstanceOf(IntegrityError)
  })

  it('verify finds a changed older manifest, an older segment and a media object that readVault does not open', async () => {
    const dek = await testDek()
    const chain = await loadFixture('main')
    await flipByte(chain, 'vault/manifests/000000000002-op-0002')
    expect((await readVault(chain, dek)).revision).toBe(5)
    const chainReport = await verifyVault(chain, dek)
    expect(chainReport.ok).toBe(false)
    expect(chainReport.chainComplete).toBe(false)
    expect(chainReport.problems.join('\n')).toContain('revision 2')

    const media = await loadFixture('main')
    await flipByte(media, 'voice/call-0001.wav')
    const mediaReport = await verifyVault(media, dek)
    expect(mediaReport.ok).toBe(false)
    expect(mediaReport.problems.join('\n')).toContain('voice/call-0001.wav')

    const hashed = await loadFixture('main')
    const objectKey = (await hashed.list('vault/objects/'))[0]!
    const object = (await hashed.get(objectKey))!.bytes
    await hashed.put(objectKey, object.subarray(0, object.length - 1))
    expect((await verifyVault(hashed, dek)).problems.join('\n')).toContain('SHA-256')
  })

  it('a manifest whose counts do not match the resolved records fails', async () => {
    const dek = await testDek()
    const store = new MemoryObjectStore()
    let { snapshot } = await newVault(store)
    snapshot = await put(store, dek, snapshot, [await entryDraft(dek, 'e1', 'One', 'one')])
    // A writer that holds the key but miscounts: sealed correctly, counts wrong.
    const manifest = { ...snapshot.manifest!, operationId: 'op-miscount', counts: { entry: 2 } }
    const sealed = await buildManifest(dek, manifest)
    const key = manifestKey(1, 'op-miscount')
    await store.put(key, sealed.bytes)
    const pointer = await buildPointer(dek, { vaultId: manifest.vaultId, storageGeneration: 1, revision: 1, manifestKey: key, manifestSha256: sealed.sha256 })
    await store.put(POINTER_KEY, encodeJson(pointer))
    await expect(readVault(store, dek)).rejects.toThrow(/counts/)
    await expect(readVault(store, dek)).rejects.toBeInstanceOf(IntegrityError)
  })

  it('a wrong key is refused before anything is read', async () => {
    const store = await loadFixture('main')
    const wrong = await importDek(new Uint8Array(32).fill(1))
    await expect(readVault(store, wrong)).rejects.toBeInstanceOf(KeyError)
    await expect(unlockWithRecoveryCode(await readHeader(store), 'ABCD-2345-WXYZ-0000')).rejects.toBeInstanceOf(KeyError)
  })
})

describe('rollback', () => {
  it('an older valid pointer put back is detected when a last-seen revision is supplied', async () => {
    const dek = await testDek()
    const store = new MemoryObjectStore()
    let { snapshot } = await newVault(store)
    snapshot = await put(store, dek, snapshot, [await entryDraft(dek, 'e1', 'One', 'one')])
    const oldPointer = (await store.get(POINTER_KEY))!.bytes
    snapshot = await put(store, dek, snapshot, [await entryDraft(dek, 'e2', 'Two', 'two')])
    const seen = { revision: snapshot.revision, storageGeneration: snapshot.storageGeneration, manifestSha256: snapshot.pointer!.manifestSha256 }
    expect((await readVault(store, dek, { lastSeen: seen })).revision).toBe(2)

    // Someone with bucket access restores the revision 1 pointer. It is genuine and its seal opens.
    await store.put(POINTER_KEY, oldPointer)
    const blind = await readVault(store, dek)
    expect(blind.revision).toBe(1)
    const failure = await readVault(store, dek, { lastSeen: seen }).catch((e) => e)
    expect(failure).toBeInstanceOf(RollbackError)
    expect(failure.seenRevision).toBe(2)
    expect(failure.foundRevision).toBe(1)
    const report = await verifyVault(store, dek, { lastSeen: seen })
    expect(report.ok).toBe(false)
  })

  it('a removed pointer and a forked revision are detected', async () => {
    const dek = await testDek()
    const store = new MemoryObjectStore()
    const { snapshot: empty } = await newVault(store)
    const fork = store.clone()
    const a = await put(store, dek, empty, [await entryDraft(dek, 'e1', 'One', 'one')])
    const b = await put(fork, dek, empty, [await entryDraft(dek, 'e1', 'Other', 'other')])
    expect(a.pointer!.manifestSha256).not.toBe(b.pointer!.manifestSha256)
    await expect(
      readVault(fork, dek, { lastSeen: { revision: 1, manifestSha256: a.pointer!.manifestSha256 } }),
    ).rejects.toBeInstanceOf(RollbackError)
    const { snapshot: fresh } = await newVault(new MemoryObjectStore())
    expect(fresh.revision).toBe(0)
    const bare = new MemoryObjectStore()
    await bare.put(HEADER_KEY, (await store.get(HEADER_KEY))!.bytes)
    await expect(readVault(bare, dek, { lastSeen: { revision: 1 } })).rejects.toBeInstanceOf(RollbackError)
  })
})

describe('format version 2', () => {
  it('opens read-only when the layout parses, and commit refuses before any write', async () => {
    const dek = await testDek()
    const store = await loadFixture('format-v2')
    const snapshot = await readVault(store, dek)
    expect(snapshot.header.formatVersion).toBe(2)
    expect(snapshot.readOnly).toBe(true)
    expect(listEntries(snapshot.state).map((e) => e.id)).toEqual(['entry-future'])
    await expect(put(store, dek, snapshot, [await entryDraft(dek, 'e1', 'One', 'one')])).rejects.toBeInstanceOf(UnsupportedFormatVersionError)
    // Clearing the flag by hand does not help: the header still says 2.
    await expect(put(store, dek, { ...snapshot, readOnly: false }, [await entryDraft(dek, 'e1', 'One', 'one')])).rejects.toBeInstanceOf(UnsupportedFormatVersionError)
    expect(store.writes).toBe(0)
    const report = await verifyVault(store, dek)
    expect(report.ok).toBe(true)
    expect(report.readOnly).toBe(true)
  })

  it('is refused outright when the layout does not parse', async () => {
    const dek = await testDek()
    const header = await loadFixture('format-v2')
    await mutateText(header, HEADER_KEY, (t) => t.replace('A256GCM-envelope-v1', 'XChaCha20-envelope-v2'))
    await expect(readHeader(header)).rejects.toBeInstanceOf(UnsupportedFormatVersionError)
    await expect(readVault(header, dek)).rejects.toBeInstanceOf(UnsupportedFormatVersionError)

    const body = await loadFixture('format-v2')
    await flipByte(body, 'vault/manifests/000000000001-op-0001')
    await expect(readVault(body, dek)).rejects.toBeInstanceOf(UnsupportedFormatVersionError)
    expect(header.writes + body.writes).toBe(2)
  })

  it('a header edited down to version 1 is caught, because the manifest carries the version under the key', async () => {
    const dek = await testDek()
    const store = await loadFixture('format-v2')
    await mutateText(store, HEADER_KEY, (t) => t.replace('"formatVersion": 2', '"formatVersion": 1'))
    await expect(readVault(store, dek)).rejects.toBeInstanceOf(IntegrityError)
    await mutateText(store, POINTER_KEY, (t) => t.replace('"formatVersion": 2', '"formatVersion": 1'))
    expect(parseHeader((await store.get(HEADER_KEY))!.bytes).formatVersion).toBe(1)
    await expect(readVault(store, dek)).rejects.toBeInstanceOf(IntegrityError)
  })

  it('the same edit on a version 1 vault, up to version 2, cannot be used to write either', async () => {
    const dek = await testDek()
    const store = await loadFixture('main')
    await mutateText(store, HEADER_KEY, (t) => t.replace('"formatVersion": 1', '"formatVersion": 2'))
    await expect(readVault(store, dek)).rejects.toBeInstanceOf(UnsupportedFormatVersionError)
  })
})
