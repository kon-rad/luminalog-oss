import { describe, it, expect, beforeAll, beforeEach, vi } from 'vitest'
import { isEncryptedField } from '@/lib/crypto/envelope'

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/

// Shared spies for the mocked Firestore/api surface.
const mocks = vi.hoisted(() => ({
  setDoc: vi.fn(),
  updateDoc: vi.fn(),
  deleteDoc: vi.fn(),
  getDoc: vi.fn(),
  writeBatchSet: vi.fn(),
  writeBatchUpdate: vi.fn(),
  writeBatchDelete: vi.fn(),
  writeBatchCommit: vi.fn(),
  apiPost: vi.fn(),
  dek: null as CryptoKey | null,
}))

vi.mock('@/lib/firebase', () => ({
  auth: {
    get currentUser() {
      return { uid: 'user-abc' }
    },
  },
  db: { __db: true },
}))

vi.mock('@/lib/crypto/dek', () => ({
  getCachedDEK: () => mocks.dek,
  installDEK: async () => mocks.dek,
}))

vi.mock('@/lib/api/client', () => ({
  apiPost: (...args: unknown[]) => mocks.apiPost(...args),
}))

vi.mock('firebase/firestore', async (importOriginal) => {
  const actual = await importOriginal<typeof import('firebase/firestore')>()
  return {
    ...actual,
    doc: vi.fn((_db: unknown, ...path: string[]) => ({ __ref: path.join('/') })),
    collection: vi.fn((_db: unknown, path: string) => ({ __collection: path })),
    query: vi.fn((...args: unknown[]) => ({ __query: args })),
    where: vi.fn(),
    orderBy: vi.fn(),
    onSnapshot: vi.fn(),
    getDoc: (...args: unknown[]) => mocks.getDoc(...args),
    setDoc: (...args: unknown[]) => mocks.setDoc(...args),
    updateDoc: (...args: unknown[]) => mocks.updateDoc(...args),
    deleteDoc: (...args: unknown[]) => mocks.deleteDoc(...args),
    writeBatch: vi.fn(() => ({
      set: (...args: unknown[]) => mocks.writeBatchSet(...args),
      update: (...args: unknown[]) => mocks.writeBatchUpdate(...args),
      delete: (...args: unknown[]) => mocks.writeBatchDelete(...args),
      commit: (...args: unknown[]) => mocks.writeBatchCommit(...args),
    })),
    serverTimestamp: vi.fn(() => ({ __serverTimestamp: true })),
    increment: vi.fn((amount: number) => ({ __increment: amount })),
    arrayUnion: vi.fn((v: unknown) => ({ __arrayUnion: v })),
  }
})

import { applyEntryEdit, createTextEntry, deleteEntry, requestIndex, updateContent } from '@/lib/firestore/journals'
import { Timestamp } from 'firebase/firestore'

let key: CryptoKey

beforeAll(async () => {
  key = await crypto.subtle.importKey('raw', new Uint8Array(32), 'AES-GCM', false, [
    'encrypt',
    'decrypt',
  ])
  mocks.dek = key
})

beforeEach(() => {
  mocks.setDoc.mockReset()
  mocks.updateDoc.mockReset()
  mocks.deleteDoc.mockReset()
  mocks.getDoc.mockReset()
  mocks.writeBatchSet.mockReset()
  mocks.writeBatchUpdate.mockReset()
  mocks.writeBatchDelete.mockReset()
  mocks.writeBatchCommit.mockReset()
  mocks.apiPost.mockReset()
  // Default: the doc doesn't exist yet, so `createTextEntry` takes the
  // batch create path (matches today's behavior unless a test overrides).
  mocks.getDoc.mockResolvedValue({ exists: () => false })
})

describe('createTextEntry', () => {
  it('atomically creates the journal doc and graphSourceRegistry entry in one batch', async () => {
    const id = await createTextEntry({ title: 'My Title', content: 'four little words here' })

    expect(mocks.writeBatchSet).toHaveBeenCalledTimes(2)
    expect(mocks.writeBatchCommit).toHaveBeenCalledTimes(1)

    const [ref, map] = mocks.writeBatchSet.mock.calls[0]
    expect((ref as { __ref: string }).__ref).toBe(`journals/${id}`)

    expect(map.graphSourceIncarnation).toMatch(UUID_RE)
    expect(map.graphSourceGeneration).toBe(1)
    expect(map.type).toBe('text')
    expect(map.userId).toBe('user-abc')
    expect(isEncryptedField(map.title)).toBe(true)
    expect(isEncryptedField(map.content)).toBe(true)
    expect(map.vector).toEqual({ status: 'pending', chunkCount: 0 })
    expect(map.wordCount).toBe(4)
    expect(map.excludeFromShare).toBe(false)
    expect(map.media).toEqual([])
    expect(typeof id).toBe('string')
    expect(id.length).toBeGreaterThan(0)

    const [regRef, regDoc] = mocks.writeBatchSet.mock.calls[1]
    expect((regRef as { __ref: string }).__ref).toBe(`userFacts/user-abc/graphSourceRegistry/journal_${id}`)
    expect(regDoc).toEqual({
      incarnation: map.graphSourceIncarnation,
      generation: 1,
      deleted: false,
    })
  })

  it('uses the caller-supplied id instead of generating one', async () => {
    const id = await createTextEntry({ title: 't', content: 'c' }, 'draft-123')

    expect(id).toBe('draft-123')
    const [ref] = mocks.writeBatchSet.mock.calls[0]
    expect((ref as { __ref: string }).__ref).toBe('journals/draft-123')
    const [regRef] = mocks.writeBatchSet.mock.calls[1]
    expect((regRef as { __ref: string }).__ref).toBe('userFacts/user-abc/graphSourceRegistry/journal_draft-123')
  })

  it('degrades to a targeted batch update (not set) when the doc already exists, so server-owned fields are not clobbered', async () => {
    mocks.getDoc.mockResolvedValue({ exists: () => true })

    const id = await createTextEntry({ title: 'Updated Title', content: 'updated content here' }, 'existing-doc')

    expect(id).toBe('existing-doc')
    expect(mocks.writeBatchSet).not.toHaveBeenCalled()
    expect(mocks.writeBatchUpdate).toHaveBeenCalledTimes(2)
    expect(mocks.writeBatchCommit).toHaveBeenCalledTimes(1)

    const [ref, patch] = mocks.writeBatchUpdate.mock.calls[0]
    expect((ref as { __ref: string }).__ref).toBe('journals/existing-doc')
    expect(isEncryptedField(patch.title)).toBe(true)
    expect(isEncryptedField(patch.content)).toBe(true)
    expect(patch.graphSourceGeneration).toEqual({ __increment: 1 })
    expect(patch.graphSourceIncarnation).toBeUndefined()
    expect(patch.wordCount).toBe(3)
    expect(patch.updatedAt).toEqual({ __serverTimestamp: true })
    // Server-owned fields (vector/summary/insights/prompts) must be absent:
    // this is a targeted patch, not a full-map overwrite.
    expect(patch.vector).toBeUndefined()
    expect(patch.summary).toBeUndefined()
    expect(patch.insights).toBeUndefined()
    expect(patch.prompts).toBeUndefined()

    const [regRef, regPatch] = mocks.writeBatchUpdate.mock.calls[1]
    expect((regRef as { __ref: string }).__ref).toBe('userFacts/user-abc/graphSourceRegistry/journal_existing-doc')
    expect(regPatch).toEqual({ generation: { __increment: 1 }, deleted: false })
  })
})

describe('requestIndex', () => {
  it('swallows a rejected apiPost and never throws', async () => {
    mocks.apiPost.mockRejectedValue(new Error('network down'))

    await expect(requestIndex('journal-1')).resolves.toBeUndefined()
    expect(mocks.apiPost).toHaveBeenCalledWith('/api/rag/index', { journalId: 'journal-1' }, undefined, { origin: 'background' })
  })
})

describe('applyEntryEdit', () => {
  it('atomically updates encrypted title+content, wordCount, editHistory, contentEditedAt, and registry generation', async () => {
    const editedAt = new Date('2026-07-10T12:00:00.000Z')

    await applyEntryEdit('journal-1', 'New Title', 'a longer new body here', ['title', 'content'], editedAt)

    expect(mocks.writeBatchUpdate).toHaveBeenCalledTimes(2)
    expect(mocks.writeBatchCommit).toHaveBeenCalledTimes(1)
    const [ref, patch] = mocks.writeBatchUpdate.mock.calls[0]
    expect((ref as { __ref: string }).__ref).toBe('journals/journal-1')
    expect(isEncryptedField(patch.title)).toBe(true)
    expect(isEncryptedField(patch.content)).toBe(true)
    expect(patch.graphSourceGeneration).toEqual({ __increment: 1 })
    expect(patch.wordCount).toBe(5)
    expect(patch.updatedAt).toEqual({ __serverTimestamp: true })
    // editHistory is appended, not overwritten.
    expect(patch.editHistory).toMatchObject({ __arrayUnion: { fields: ['title', 'content'] } })
    // Content changed → contentEditedAt is stamped so the summary is flagged stale.
    expect(patch.contentEditedAt).toBeInstanceOf(Timestamp)
    expect((patch.contentEditedAt as Timestamp).toMillis()).toBe(editedAt.getTime())

    const [regRef, regPatch] = mocks.writeBatchUpdate.mock.calls[1]
    expect((regRef as { __ref: string }).__ref).toBe('userFacts/user-abc/graphSourceRegistry/journal_journal-1')
    expect(regPatch).toEqual({ generation: { __increment: 1 }, deleted: false })
  })

  it('omits contentEditedAt for a title-only edit (undefined contentEditedAt) so the summary is NOT flagged stale', async () => {
    await applyEntryEdit('journal-1', 'Just A New Title', 'unchanged body', ['title'], undefined)

    const [, patch] = mocks.writeBatchUpdate.mock.calls[0]
    expect(isEncryptedField(patch.title)).toBe(true)
    expect(patch.editHistory).toMatchObject({ __arrayUnion: { fields: ['title'] } })
    expect('contentEditedAt' in patch).toBe(false)
  })
})

describe('journal generation fence writes', () => {
  it('rotates journal and registry generation on each content write, including a title edit that rewrites content', async () => {
    await updateContent('journal-1', 'first')
    await updateContent('journal-1', 'second')
    await applyEntryEdit('journal-1', 'Title', 'second', ['title'])
    expect(mocks.writeBatchCommit).toHaveBeenCalledTimes(3)
    const journalGenerations = mocks.writeBatchUpdate.mock.calls
      .filter(([ref]) => (ref as { __ref: string }).__ref === 'journals/journal-1')
      .map(([, patch]) => patch.graphSourceGeneration)
    const registryPatches = mocks.writeBatchUpdate.mock.calls
      .filter(([ref]) => (ref as { __ref: string }).__ref === 'userFacts/user-abc/graphSourceRegistry/journal_journal-1')
      .map(([, patch]) => patch)
    expect(journalGenerations).toEqual([{ __increment: 1 }, { __increment: 1 }, { __increment: 1 }])
    expect(registryPatches).toEqual([
      { generation: { __increment: 1 }, deleted: false },
      { generation: { __increment: 1 }, deleted: false },
      { generation: { __increment: 1 }, deleted: false },
    ])
  })
})

describe('deleteEntry', () => {
  it('atomically deletes the journal doc and tombstones its graphSourceRegistry entry', async () => {
    await deleteEntry('journal-1')

    expect(mocks.writeBatchDelete).toHaveBeenCalledTimes(1)
    expect(mocks.writeBatchUpdate).toHaveBeenCalledTimes(1)
    expect(mocks.writeBatchCommit).toHaveBeenCalledTimes(1)

    const [ref] = mocks.writeBatchDelete.mock.calls[0]
    expect((ref as { __ref: string }).__ref).toBe('journals/journal-1')

    const [regRef, regPatch] = mocks.writeBatchUpdate.mock.calls[0]
    expect((regRef as { __ref: string }).__ref).toBe('userFacts/user-abc/graphSourceRegistry/journal_journal-1')
    expect(regPatch).toEqual({ generation: { __increment: 1 }, deleted: true })
  })
})
