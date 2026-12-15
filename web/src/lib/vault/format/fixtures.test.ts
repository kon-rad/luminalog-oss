// The shared fixture vault of packages/argo-vault, decoded through the web
// module: the session data key from lib/crypto/dek, the codec from
// lib/vault/format, and the objects fetched through the signed URL store.

import { readFile } from 'node:fs/promises'
import { join } from 'node:path'
import { afterEach, beforeAll, describe, expect, it } from 'vitest'
import { clearDEK, installDEK } from '@/lib/crypto/dek'
import {
  allMediaRefs,
  commit,
  conversationMessages,
  decryptLLM1,
  fromHex,
  isChunkMap,
  isGeneric,
  KeyError,
  listConversations,
  listEntries,
  liveRecords,
  mediaRefs,
  MemoryObjectStore,
  openEntry,
  openFields,
  openGeneric,
  openMessage,
  openSessionVault,
  readHeader,
  seal,
  sessionVaultKey,
  sha256Hex,
  tombstones,
  unlockVaultWithSessionKey,
  unlockWithRecoveryCode,
  UnsupportedFormatVersionError,
  VaultLockedError,
  type ObjectStore,
  type RecordDraft,
  type VaultSnapshot,
} from './index'
import { SignedUrlObjectStore } from '../storage/signedUrlStore'
import { FakeVaultBackend, FIXTURES, fixtureObjects } from '../testing/fakeVaultBackend'

const expected = JSON.parse(await readFile(join(FIXTURES, 'expected.json'), 'utf8'))
const keys = JSON.parse(await readFile(join(FIXTURES, 'keys.json'), 'utf8'))

async function memoryFixture(name: 'main' | 'format-v2'): Promise<MemoryObjectStore> {
  const store = new MemoryObjectStore()
  for (const [key, bytes] of await fixtureObjects(name)) await store.put(key, bytes)
  store.writes = 0
  return store
}

async function signedFixture(name: 'main' | 'format-v2'): Promise<{ store: SignedUrlObjectStore; backend: FakeVaultBackend }> {
  const backend = new FakeVaultBackend()
  await backend.load(await fixtureObjects(name))
  const store = new SignedUrlObjectStore({
    account: 'fixture',
    currentAccount: () => 'fixture',
    getToken: async () => 'token',
    fetch: backend.fetch,
    now: () => backend.nowMs,
  })
  return { store, backend }
}

afterEach(() => clearDEK())

describe('the session data key', () => {
  it('is refused while the app is locked', async () => {
    const store = await memoryFixture('main')
    expect(() => sessionVaultKey()).toThrow(VaultLockedError)
    await expect(openSessionVault(store)).rejects.toBeInstanceOf(VaultLockedError)
  })

  it('opens the vault: the key lib/crypto installs is the vault data key', async () => {
    const store = await memoryFixture('main')
    const installed = await installDEK(fromHex(keys.dekHex))
    const dek = await unlockVaultWithSessionKey(await readHeader(store))
    expect(dek).toBe(installed)
    expect(dek.extractable).toBe(false)
  })

  it('is refused by a vault it does not belong to', async () => {
    const store = await memoryFixture('main')
    await installDEK(new Uint8Array(32).fill(7))
    await expect(openSessionVault(store)).rejects.toBeInstanceOf(KeyError)
  })

  it('is the key the recovery slot of the header wraps', async () => {
    const store = await memoryFixture('main')
    await installDEK(fromHex(keys.dekHex))
    const viaCode = await unlockWithRecoveryCode(await readHeader(store), keys.recoveryCode)
    const entry = listEntries((await openSessionVault(store)).snapshot.state)[0]
    expect((await openEntry(viaCode, entry)).fields).toEqual((await openEntry(sessionVaultKey(), entry)).fields)
  })
})

describe.each([
  ['an in-memory store', async () => (await memoryFixture('main')) as ObjectStore],
  ['the signed URL store', async () => (await signedFixture('main')).store as ObjectStore],
])('fixtures/v1/main through the web module and %s', (_name, open) => {
  let store: ObjectStore
  let dek: CryptoKey
  let snapshot: VaultSnapshot

  beforeAll(async () => {
    store = await open()
    await installDEK(fromHex(keys.dekHex))
    ;({ dek, snapshot } = await openSessionVault(store))
  })

  it('reads the expected head', () => {
    expect(snapshot.header.vaultId).toBe(expected.vault.vaultId)
    expect(snapshot.header.formatVersion).toBe(expected.vault.formatVersion)
    expect(snapshot.revision).toBe(expected.vault.revision)
    expect(snapshot.storageGeneration).toBe(expected.vault.storageGeneration)
    expect(snapshot.readOnly).toBe(false)
    expect(snapshot.pointer!.manifestSha256).toBe(expected.vault.manifestSha256)
    expect(snapshot.manifest!.counts).toEqual(expected.vault.counts)
    expect(snapshot.manifest!.checkpoint!.revision).toBe(expected.vault.checkpointRevision)
    expect(snapshot.manifest!.segments.map((s) => s.firstRevision)).toEqual(expected.vault.listedSegmentRevisions)
  })

  it('decrypts every entry to the expected plaintext, in timeline order', async () => {
    const entries = listEntries(snapshot.state)
    expect(entries.map((e) => e.id)).toEqual(expected.entriesNewestFirst.map((e: { id: string }) => e.id))
    for (const [i, entry] of entries.entries()) {
      const want = expected.entriesNewestFirst[i]
      const plain = await openEntry(dek, entry)
      expect(plain.fields).toEqual(want.fields)
      expect(plain.prompts).toEqual(want.prompts)
      expect(entry.rev).toBe(want.rev)
      expect(entry.entryType).toBe(want.entryType)
      expect(entry.createdAtMs).toBe(want.createdAtMs)
      expect(entry.updatedAtMs).toBe(want.updatedAtMs)
      expect(entry.links).toEqual(want.links)
      expect(mediaRefs(entry).map((m) => m.ref)).toEqual(want.attachmentRefs)
    }
  })

  it('decrypts the conversation and its message batches in order', async () => {
    const want = expected.conversations[0]
    const [conversation] = listConversations(snapshot.state)
    expect(conversation.id).toBe(want.id)
    expect(conversation.batchCount).toBe(want.batchCount)
    expect(await openFields(dek, conversation.fields)).toEqual(want.fields)
    expect(
      conversation.sessions.map((s) => ({ sessionId: s.sessionId, mode: s.mode, recordingRef: s.recording!.ref })),
    ).toEqual(want.sessions)
    const messages = conversationMessages(snapshot.state, want.id)
    expect(messages).toHaveLength(want.messagesInOrder.length)
    for (const [i, message] of messages.entries()) {
      expect(await openMessage(dek, message)).toEqual(want.messagesInOrder[i])
    }
    expect(liveRecords(snapshot.state).find(isChunkMap)!.chunks).toEqual(want.chunkMap)
  })

  it('decrypts the other record kinds', async () => {
    const records = liveRecords(snapshot.state).filter(isGeneric)
    expect(records.map((r) => r.id).sort()).toEqual(expected.otherRecords.map((r: { id: string }) => r.id).sort())
    for (const want of expected.otherRecords) {
      const record = records.find((r) => r.id === want.id)!
      expect(record.t).toBe(want.t)
      expect(await openGeneric(dek, record)).toEqual({ fields: want.fields, lists: want.lists })
    }
  })

  it('keeps the deletion deleted, ignores the write over it, and honours the undelete', () => {
    expect(tombstones(snapshot.state).map((t) => ({ id: t.id, itemType: t.itemType, rev: t.rev }))).toEqual(
      expected.tombstones,
    )
    expect(snapshot.state.ignored).toEqual(expected.ignoredRecords)
    const live = new Set(liveRecords(snapshot.state).map((r) => r.id))
    expect(live.has('entry-deleted')).toBe(false)
    expect(live.has(expected.undeleted[0].id)).toBe(true)
    expect(live.has(expected.conflictSiblings[0].id)).toBe(true)
  })

  it('decrypts every media object to the expected bytes', async () => {
    const refs = allMediaRefs(snapshot.state)
    expect(refs.map((m) => m.ref)).toEqual(expected.media.map((m: { ref: string }) => m.ref).sort())
    for (const want of expected.media) {
      const object = (await store.get(want.ref))!
      expect(object.bytes).toHaveLength(want.storedBytes)
      expect(await sha256Hex(object.bytes)).toBe(want.storedSha256)
      const plain = await decryptLLM1(dek, object.bytes)
      expect(plain).toHaveLength(want.plaintextBytes)
      expect(await sha256Hex(plain)).toBe(want.plaintextSha256)
    }
  })
})

describe('fixtures/v1/format-v2', () => {
  async function draft(dek: CryptoKey): Promise<RecordDraft> {
    return {
      t: 'entry',
      id: 'entry-from-v1-client',
      createdAtMs: 1_700_000_000_000,
      updatedAtMs: 1_700_000_000_000,
      entryType: 'text',
      wordCount: 1,
      excludeFromShare: false,
      fields: { title: await seal(dek, 't', 'journals.title'), content: await seal(dek, 'c', 'journals.content') },
      prompts: [],
      meta: {},
      attachments: [],
      graph: null,
      links: [],
    } as RecordDraft
  }

  it('opens read-only and the commit is refused before anything is sent to storage', async () => {
    const { store, backend } = await signedFixture('format-v2')
    await installDEK(fromHex(keys.dekHex))
    const { dek, snapshot } = await openSessionVault(store)
    expect(snapshot.header.formatVersion).toBe(expected.formatVersion2.formatVersion)
    expect(snapshot.readOnly).toBe(true)
    const [entry] = listEntries(snapshot.state)
    expect((await openEntry(dek, entry)).fields).toEqual(expected.formatVersion2.entries[0].fields)

    const before = { calls: backend.calls, objects: new Map(backend.objects) }
    const refused = await commit(store, dek, snapshot, {
      records: [await draft(dek)],
      operationId: 'op-00000001',
      deviceId: 'web-test',
      committedAtMs: 1_700_000_000_001,
    }).catch((e) => e)
    expect(refused).toBeInstanceOf(UnsupportedFormatVersionError)
    expect(refused.formatVersion).toBe(2)
    expect(backend.calls).toBe(before.calls)
    expect(backend.objects).toEqual(before.objects)
    expect(backend.storageCalls.filter((c) => c.method !== 'GET')).toEqual([])
  })
})
