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
  apiPut: vi.fn(),
  apiDelete: vi.fn(),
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

vi.mock('@/lib/api/client', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/lib/api/client')>()),
  apiPost: (...args: unknown[]) => mocks.apiPost(...args),
  apiPut: (...args: unknown[]) => mocks.apiPut(...args),
  apiDelete: (...args: unknown[]) => mocks.apiDelete(...args),
}))

// The on-device vector blob path is a separate index with its own tests.
vi.mock('@/lib/vectors/coordinator-singleton', () => ({
  indexEntrySafe: vi.fn(async () => {}),
  removeEntrySafe: vi.fn(async () => {}),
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

import { applyEntryEdit, createTextEntry, deleteEntry, updateContent } from '@/lib/firestore/journals'
import { ApiError, ProRequiredError } from '@/lib/api/client'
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
  mocks.apiPut.mockReset().mockResolvedValue({ ok: true })
  mocks.apiDelete.mockReset().mockResolvedValue({ deleted: true })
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

describe('search index after a save', () => {
  const settle = () => new Promise((resolve) => setTimeout(resolve, 10))
  const created = new Date('2026-07-10T23:59:59.000Z') // day 20644 (UTC)

  it('create sends PUT /api/rag/index with the iOS body shape', async () => {
    const id = await createTextEntry({ title: 'Trip', content: 'four little words here', createdAt: created })
    await vi.waitFor(() => expect(mocks.apiPut).toHaveBeenCalledTimes(1))

    expect(mocks.apiPut).toHaveBeenCalledWith('/api/rag/index', {
      entryId: id, type: 'text', dayIndex: 20644, wordCount: 4, chunks: ['four little words here'],
    }, { origin: 'background' })
    // The old POST { journalId } request is gone.
    expect(mocks.apiPost).not.toHaveBeenCalled()
  })

  it('a long entry is sent as overlapping 600-character chunks, content only', async () => {
    const content = 'a'.repeat(1300)
    await createTextEntry({ title: 'Never indexed title', content, createdAt: created })
    await vi.waitFor(() => expect(mocks.apiPut).toHaveBeenCalledTimes(1))

    const body = mocks.apiPut.mock.calls[0][1]
    expect(body.chunks.map((chunk: string) => chunk.length)).toEqual([600, 600, 300])
    expect(JSON.stringify(body)).not.toContain('Never indexed title')
    expect(Object.keys(body).sort()).toEqual(['chunks', 'dayIndex', 'entryId', 'type', 'wordCount'])
  })

  it('an edit that changes content reindexes under the stored creation day', async () => {
    mocks.getDoc.mockResolvedValue({ exists: () => true, data: () => ({ createdAt: Timestamp.fromDate(created) }) })

    await applyEntryEdit('journal-1', 'New Title', 'a longer new body here', ['title', 'content'], new Date())
    await vi.waitFor(() => expect(mocks.apiPut).toHaveBeenCalledTimes(1))

    expect(mocks.apiPut).toHaveBeenCalledWith('/api/rag/index', {
      entryId: 'journal-1', type: 'text', dayIndex: 20644, wordCount: 5, chunks: ['a longer new body here'],
    }, { origin: 'background' })
  })

  it('a title-only edit does not reindex: the chunks come from content alone', async () => {
    await applyEntryEdit('journal-1', 'Just A New Title', 'unchanged body', ['title'], undefined)
    await settle()
    expect(mocks.apiPut).not.toHaveBeenCalled()
  })

  it('updateContent and a re-save of an existing entry reindex', async () => {
    mocks.getDoc.mockResolvedValue({ exists: () => true, data: () => ({ createdAt: Timestamp.fromDate(created) }) })

    await updateContent('journal-1', 'appended words')
    await createTextEntry({ title: 't', content: 'saved again' }, 'journal-2')
    await vi.waitFor(() => expect(mocks.apiPut).toHaveBeenCalledTimes(2))

    expect(mocks.apiPut.mock.calls.map(([, body]) => [body.entryId, body.dayIndex, body.chunks])).toEqual([
      ['journal-1', 20644, ['appended words']],
      ['journal-2', 20644, ['saved again']],
    ])
  })

  it('emptied content sends no chunks, which clears the entry on the server', async () => {
    mocks.getDoc.mockResolvedValue({ exists: () => true, data: () => ({ createdAt: Timestamp.fromDate(created) }) })
    await applyEntryEdit('journal-1', 'Title', '   ', ['content'], new Date())
    await vi.waitFor(() => expect(mocks.apiPut).toHaveBeenCalledTimes(1))
    expect(mocks.apiPut.mock.calls[0][1]).toMatchObject({ entryId: 'journal-1', wordCount: 0, chunks: [] })
  })

  it('delete purges the chunks through DELETE /api/rag/{id}', async () => {
    await deleteEntry('journal 1')
    await vi.waitFor(() => expect(mocks.apiDelete).toHaveBeenCalledTimes(1))
    expect(mocks.apiDelete).toHaveBeenCalledWith('/api/rag/journal%201')
    expect(mocks.apiPut).not.toHaveBeenCalled()
  })

  it.each([
    ['a consent refusal (403)', () => new ApiError(403, 'AI data-sharing consent required')],
    ['a plan refusal (402)', () => new ProRequiredError('/api/rag/index')],
    ['a server error', () => new ApiError(500, 'Index failed')],
    ['a network failure', () => new TypeError('Failed to fetch')],
  ])('%s never fails the save and is tried once', async (_name, failure) => {
    mocks.apiPut.mockRejectedValue(failure())
    mocks.apiDelete.mockRejectedValue(failure())
    mocks.getDoc.mockResolvedValueOnce({ exists: () => false }).mockRejectedValue(new Error('lookup failed'))

    const id = await createTextEntry({ title: 't', content: 'kept' })
    await expect(applyEntryEdit(id, 't', 'kept and edited', ['content'], new Date())).resolves.toBeUndefined()
    await expect(deleteEntry(id)).resolves.toBeUndefined()
    await settle()

    // The three writes committed; each side effect made exactly one attempt.
    expect(mocks.writeBatchCommit).toHaveBeenCalledTimes(3)
    expect(mocks.apiPut).toHaveBeenCalledTimes(2)
    expect(mocks.apiDelete).toHaveBeenCalledTimes(1)
    // Nothing tried to grant consent or reach another route.
    expect(mocks.apiPost).not.toHaveBeenCalled()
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
