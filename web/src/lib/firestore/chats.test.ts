import { describe, it, expect, beforeAll, beforeEach, vi } from 'vitest'
import { Timestamp, where } from 'firebase/firestore'
import { isEncryptedField, encryptField } from '@/lib/crypto/envelope'
import { AAD } from '@/lib/crypto/aad'
import {
  decodeChat,
  decodeMessage,
  encodeChatCreate,
  encodeChatTitle,
} from '@/lib/firestore/codec'

let key: CryptoKey

beforeAll(async () => {
  key = await crypto.subtle.importKey('raw', new Uint8Array(32), 'AES-GCM', false, [
    'encrypt',
    'decrypt',
  ])
})

describe('chat codec: encodeChatCreate / decodeChat round-trip', () => {
  it('encodes the exact create map and round-trips through decodeChat', async () => {
    const map = await encodeChatCreate(
      { userId: 'user-1', kind: 'text', title: 'New chat' },
      key,
    )

    expect(map.userId).toBe('user-1')
    expect(map.kind).toBe('text')
    expect(isEncryptedField(map.title)).toBe(true)
    expect(map.createdAt).toBeInstanceOf(Timestamp)
    expect(map.lastMessageAt).toBeInstanceOf(Timestamp)
    expect('journalId' in map).toBe(false)
    expect('journalTitle' in map).toBe(false)

    const chat = await decodeChat('chat-1', map, key)
    expect(chat.id).toBe('chat-1')
    expect(chat.userId).toBe('user-1')
    expect(chat.kind).toBe('text')
    expect(chat.title).toBe('New chat')
    expect(chat.journalId).toBeUndefined()
    expect(chat.journalTitle).toBeUndefined()
  })

  it('preserves a read-only local route even for malformed markers', async () => {
    const map = await encodeChatCreate({ userId: 'u', kind: 'text', title: 'Example' }, key)
    expect((await decodeChat('id', map, key)).localModelID).toBeUndefined()
    for (const marker of ['removed-model', null, false, '']) {
      expect((await decodeChat('id', { ...map, localModelID: marker }, key)).localModelID).toBe(
        typeof marker === 'string' ? marker : '',
      )
    }
  })

  it('includes journalId/journalTitle only when provided', async () => {
    const map = await encodeChatCreate(
      {
        userId: 'user-1',
        kind: 'text',
        title: 'Chat about my day',
        journalId: 'journal-42',
        journalTitle: 'My Day',
      },
      key,
    )
    expect(map.journalId).toBe('journal-42')
    expect(map.journalTitle).toBe('My Day')

    const chat = await decodeChat('chat-2', map, key)
    expect(chat.journalId).toBe('journal-42')
    expect(chat.journalTitle).toBe('My Day')
    expect(chat.title).toBe('Chat about my day')
  })

  it('decodeChat is fail-soft: a corrupt title decodes to "" instead of throwing/dropping', async () => {
    const map = await encodeChatCreate({ userId: 'user-1', kind: 'text', title: 'ok' }, key)
    map.title = 'not-an-envelope'

    const chat = await decodeChat('chat-3', map, key)
    expect(chat).not.toBeNull()
    expect(chat.title).toBe('')
    expect(chat.id).toBe('chat-3')
  })

  it('defaults kind to "text" when missing', async () => {
    const chat = await decodeChat('chat-4', { userId: 'u' }, key)
    expect(chat.kind).toBe('text')
  })
})

describe('encodeChatTitle', () => {
  it('produces a { title: <envelope> } patch that decrypts back', async () => {
    const patch = await encodeChatTitle('Renamed chat', key)
    expect(isEncryptedField(patch.title)).toBe(true)
    const chat = await decodeChat('chat-5', patch, key)
    expect(chat.title).toBe('Renamed chat')
  })
})

describe('decodeMessage', () => {
  it('decrypts text/role/createdAt for a plain message with no sources', async () => {
    const data = {
      role: 'user',
      text: await encryptField(key, 'Hello there', AAD.messagesText),
      createdAt: Timestamp.fromDate(new Date('2026-07-04T00:00:00.000Z')),
    }
    const msg = await decodeMessage('msg-1', data, key)
    expect(msg).not.toBeNull()
    expect(msg!.role).toBe('user')
    expect(msg!.text).toBe('Hello there')
    expect(msg!.sources).toBeUndefined()
  })

  it('returns null when text is corrupt (fail-closed, never surfaces ciphertext)', async () => {
    const data = {
      role: 'assistant',
      text: 'not-an-envelope',
      createdAt: Timestamp.now(),
    }
    const msg = await decodeMessage('msg-2', data, key)
    expect(msg).toBeNull()
  })

  it('decrypts sources BY INDEX, preserving order, when both snippet+title are encrypted with the index-bound AAD', async () => {
    const sources = await Promise.all(
      [
        { journalId: 'j1', snippet: 'first snippet', title: 'First Title', type: 'text', date: '2026-07-01', score: 0.9 },
        { journalId: 'j2', snippet: 'second snippet', title: 'Second Title', type: 'voice', date: '2026-07-02', score: 0.8 },
      ].map(async (s, i) => ({
        journalId: s.journalId,
        snippet: await encryptField(key, s.snippet, AAD.messagesSourceSnippet(i)),
        title: await encryptField(key, s.title, AAD.messagesSourceTitle(i)),
        type: s.type,
        date: s.date,
        score: s.score,
      })),
    )

    const data = {
      role: 'assistant',
      text: await encryptField(key, 'Here is what I found', AAD.messagesText),
      createdAt: Timestamp.now(),
      sources,
    }

    const msg = await decodeMessage('msg-3', data, key)
    expect(msg).not.toBeNull()
    expect(msg!.sources).toHaveLength(2)
    expect(msg!.sources![0]).toEqual({
      journalId: 'j1',
      snippet: 'first snippet',
      title: 'First Title',
      type: 'text',
      date: '2026-07-01',
      score: 0.9,
    })
    expect(msg!.sources![1]).toEqual({
      journalId: 'j2',
      snippet: 'second snippet',
      title: 'Second Title',
      type: 'voice',
      date: '2026-07-02',
      score: 0.8,
    })
  })

  it('drops just the corrupt source (keeping the message + other sources) when one source snippet fails to decrypt', async () => {
    const goodSource = {
      journalId: 'j1',
      snippet: await encryptField(key, 'good snippet', AAD.messagesSourceSnippet(0)),
      title: await encryptField(key, 'Good Title', AAD.messagesSourceTitle(0)),
      type: 'text',
      date: '2026-07-01',
      score: 0.9,
    }
    // Encrypted with the WRONG index AAD, so openField at index 1 will fail to authenticate.
    const badSource = {
      journalId: 'j2',
      snippet: await encryptField(key, 'bad snippet', AAD.messagesSourceSnippet(99)),
      title: await encryptField(key, 'Bad Title', AAD.messagesSourceTitle(99)),
      type: 'text',
      date: '2026-07-02',
      score: 0.5,
    }

    const data = {
      role: 'assistant',
      text: await encryptField(key, 'reply', AAD.messagesText),
      createdAt: Timestamp.now(),
      sources: [goodSource, badSource],
    }

    const msg = await decodeMessage('msg-4', data, key)
    expect(msg).not.toBeNull()
    expect(msg!.sources).toHaveLength(1)
    expect(msg!.sources![0].journalId).toBe('j1')
  })
})

// --- chats repo ---

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/

const mocks = vi.hoisted(() => ({
  setDoc: vi.fn(),
  updateDoc: vi.fn(),
  deleteDoc: vi.fn(),
  getDocs: vi.fn(),
  getDoc: vi.fn(),
  getDocFromServer: vi.fn(),
  post: vi.fn(),
  runTransaction: vi.fn(),
  writeBatchSet: vi.fn(),
  writeBatchDelete: vi.fn(),
  writeBatchUpdate: vi.fn(),
  writeBatchCommit: vi.fn(),
  dek: null as CryptoKey | null,
}))

vi.mock('@/lib/api/client', () => ({ apiPost: (...args: unknown[]) => mocks.post(...args) }))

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

vi.mock('firebase/firestore', async (importOriginal) => {
  const actual = await importOriginal<typeof import('firebase/firestore')>()
  return {
    ...actual,
    doc: vi.fn((_db: unknown, ...path: string[]) => ({ __ref: path.join('/') })),
    collection: vi.fn((_db: unknown, ...path: string[]) => ({ __collection: path.join('/') })),
    query: vi.fn((...args: unknown[]) => ({ __query: args })),
    where: vi.fn(),
    orderBy: vi.fn(),
    onSnapshot: vi.fn(),
    runTransaction: mocks.runTransaction,
    increment: vi.fn((amount: number) => ({ __increment: amount })),
    getDoc: mocks.getDoc,
    getDocFromServer: mocks.getDocFromServer,
    getDocs: (...args: unknown[]) => mocks.getDocs(...args),
    setDoc: (...args: unknown[]) => mocks.setDoc(...args),
    updateDoc: (...args: unknown[]) => mocks.updateDoc(...args),
    deleteDoc: (...args: unknown[]) => mocks.deleteDoc(...args),
    writeBatch: vi.fn(() => ({
      set: (...args: unknown[]) => mocks.writeBatchSet(...args),
      delete: (...args: unknown[]) => mocks.writeBatchDelete(...args),
      update: (...args: unknown[]) => mocks.writeBatchUpdate(...args),
      commit: (...args: unknown[]) => mocks.writeBatchCommit(...args),
    })),
  }
})

import { createChat, deleteChat, updateChatTitle } from '@/lib/firestore/chats'

beforeAll(async () => {
  mocks.dek = key
})

beforeEach(() => {
  mocks.setDoc.mockReset()
  mocks.updateDoc.mockReset()
  mocks.deleteDoc.mockReset()
  mocks.getDocs.mockReset()
  mocks.getDocFromServer.mockReset().mockResolvedValue({ data: () => ({ userId: 'user-abc' }) })
  mocks.getDoc.mockReset().mockResolvedValue({ data: () => undefined })
  mocks.post.mockReset().mockResolvedValue({ hits: [] })
  mocks.writeBatchSet.mockReset()
  mocks.writeBatchDelete.mockReset()
  mocks.writeBatchUpdate.mockReset()
  mocks.writeBatchCommit.mockReset()
})

describe('createChat', () => {
  it('atomically creates an encrypted-title chat doc and its graphSourceRegistry entry in one batch', async () => {
    const id = await createChat({ kind: 'text', title: 'Hi' })

    expect(mocks.writeBatchSet).toHaveBeenCalledTimes(2)
    expect(mocks.writeBatchCommit).toHaveBeenCalledTimes(1)

    const [ref, map] = mocks.writeBatchSet.mock.calls[0]
    expect((ref as { __ref: string }).__ref).toBe(`chats/${id}`)
    expect(map.graphSourceIncarnation).toMatch(UUID_RE)
    expect(map.graphSourceGeneration).toBe(1)
    expect(map.userId).toBe('user-abc')
    expect(map.kind).toBe('text')
    expect(isEncryptedField(map.title)).toBe(true)
    expect('journalId' in map).toBe(false)
    expect('journalTitle' in map).toBe(false)
    expect(typeof id).toBe('string')
    expect(id.length).toBeGreaterThan(0)

    const [regRef, regDoc] = mocks.writeBatchSet.mock.calls[1]
    expect((regRef as { __ref: string }).__ref).toBe(`userFacts/user-abc/graphSourceRegistry/chat_${id}`)
    expect(regDoc).toEqual({
      incarnation: map.graphSourceIncarnation,
      generation: 1,
      deleted: false,
    })
  })

  it('defaults kind to "text" and title to "New chat" when omitted', async () => {
    await createChat()
    const [, map] = mocks.writeBatchSet.mock.calls[0]
    expect(map.kind).toBe('text')
    const decoded = await decodeChat('x', map, key)
    expect(decoded.title).toBe('New chat')
  })

  it('includes journalId/journalTitle only when passed', async () => {
    await createChat({ journalId: 'j-1', journalTitle: 'My Journal' })
    const [, map] = mocks.writeBatchSet.mock.calls[0]
    expect(map.journalId).toBe('j-1')
    expect(map.journalTitle).toBe('My Journal')
  })
})

describe('updateChatTitle', () => {
  it('atomically updates the encrypted title, parent generation, and registry generation', async () => {
    await updateChatTitle('chat-1', 'Renamed')
    expect(mocks.writeBatchUpdate).toHaveBeenCalledTimes(2)
    expect(mocks.writeBatchCommit).toHaveBeenCalledTimes(1)

    const [ref, patch] = mocks.writeBatchUpdate.mock.calls[0]
    expect((ref as { __ref: string }).__ref).toBe('chats/chat-1')
    expect(isEncryptedField(patch.title)).toBe(true)
    expect(patch.graphSourceGeneration).toEqual({ __increment: 1 })

    const [regRef, regPatch] = mocks.writeBatchUpdate.mock.calls[1]
    expect((regRef as { __ref: string }).__ref).toBe('userFacts/user-abc/graphSourceRegistry/chat_chat-1')
    expect(regPatch).toEqual({ generation: { __increment: 1 }, deleted: false })
  })
})

describe('deleteChat', () => {
  it('deletes a small batch of messages in one pass then atomically deletes the chat doc and tombstones its registry', async () => {
    mocks.getDocs.mockResolvedValueOnce({
      empty: false,
      docs: [{ ref: { __ref: 'm1' } }, { ref: { __ref: 'm2' } }],
    })

    await deleteChat('chat-1')

    // 2 docs fit in a single ≤400 chunk, so the whole subcollection is
    // cleared in one getDocs/batch pass — no second (empty) query needed.
    expect(mocks.getDocs).toHaveBeenCalledTimes(1)
    expect(mocks.writeBatchDelete).toHaveBeenCalledTimes(3)
    expect(mocks.writeBatchDelete).toHaveBeenNthCalledWith(3, { __ref: 'chats/chat-1' })
    expect(mocks.writeBatchUpdate).toHaveBeenNthCalledWith(1, { __ref: 'chats/chat-1' }, { graphSourceGeneration: { __increment: 1 } })
    expect(mocks.writeBatchUpdate).toHaveBeenNthCalledWith(2, { __ref: 'userFacts/user-abc/graphSourceRegistry/chat_chat-1' }, { generation: { __increment: 1 }, deleted: false })
    expect(mocks.writeBatchUpdate).toHaveBeenNthCalledWith(3, { __ref: 'userFacts/user-abc/graphSourceRegistry/chat_chat-1' }, { generation: { __increment: 1 }, deleted: true })
    expect(mocks.writeBatchCommit).toHaveBeenCalledTimes(2)
  })

  it('loops across multiple ≤400 batches when the subcollection is larger than one chunk', async () => {
    // The query itself is capped at `limit(DELETE_BATCH_SIZE)` (FIX D), so a
    // single getDocs call can never return more than 400 docs — a
    // full 400-doc page means there may be more, so deleteChat must delete
    // that page, then re-query and delete the 1 leftover from a second page.
    const firstPage = Array.from({ length: 400 }, (_, i) => ({ ref: { __ref: `m${i}` } }))
    const secondPage = [{ ref: { __ref: 'm400' } }]
    mocks.getDocs
      .mockResolvedValueOnce({ empty: false, docs: firstPage })
      .mockResolvedValueOnce({ empty: false, docs: secondPage })

    await deleteChat('chat-big')

    expect(mocks.getDocs).toHaveBeenCalledTimes(2)
    const parentGenerations = mocks.writeBatchUpdate.mock.calls
      .filter(([ref]) => (ref as { __ref: string }).__ref === 'chats/chat-big')
      .map(([, patch]) => patch.graphSourceGeneration)
    expect(parentGenerations).toEqual([{ __increment: 1 }, { __increment: 1 }])
    const registryPatches = mocks.writeBatchUpdate.mock.calls
      .filter(([ref]) => (ref as { __ref: string }).__ref === 'userFacts/user-abc/graphSourceRegistry/chat_chat-big')
      .map(([, patch]) => patch)
    expect(registryPatches).toEqual([
      { generation: { __increment: 1 }, deleted: false },
      { generation: { __increment: 1 }, deleted: false },
      { generation: { __increment: 1 }, deleted: true },
    ])
    expect(mocks.writeBatchDelete).toHaveBeenCalledTimes(402)
    expect(mocks.writeBatchCommit).toHaveBeenCalledTimes(3)
  })

  it('atomically deletes the chat doc and tombstones its registry when there are no messages', async () => {
    mocks.getDocs.mockResolvedValueOnce({ empty: true, docs: [] })

    await deleteChat('chat-2')

    expect(mocks.writeBatchDelete).toHaveBeenCalledTimes(1)
    expect(mocks.writeBatchDelete).toHaveBeenCalledWith({ __ref: 'chats/chat-2' })
    expect(mocks.writeBatchUpdate).toHaveBeenCalledTimes(1)
    expect(mocks.writeBatchUpdate).toHaveBeenCalledWith(
      { __ref: 'userFacts/user-abc/graphSourceRegistry/chat_chat-2' },
      { generation: { __increment: 1 }, deleted: true },
    )
    expect(mocks.writeBatchCommit).toHaveBeenCalledTimes(1)
  })
})

describe('client-encrypted chat turns', () => {
  const chat = { id: 'new', userId: 'user-abc', kind: 'text' as const, title: '', createdAt: new Date(), lastMessageAt: new Date() }

  it('writes a decryptable opener and does not overwrite it on retry or insert it after a user turn', async () => {
    const { saveMessage } = await import('./chatOpening')
    const createdAt = Timestamp.now()
    const parent = { userId: chat.userId, createdAt, lastMessageAt: createdAt }
    let existing = false
    const tx = {
      get: async (ref: { __ref: string }) => ref.__ref.startsWith('chats/')
        ? { exists: () => true, data: () => parent }
        : { exists: () => existing },
      set: vi.fn(), update: vi.fn(),
    }
    mocks.runTransaction.mockImplementation(async (_db, body) => body(tx))
    await saveMessage(chat, key, 'opening', 'assistant', 'How was rehearsal?')
    const [ref, payload] = tx.set.mock.calls[0]
    expect(ref.__ref).toBe('messages/opening')
    expect(tx.update).toHaveBeenCalledTimes(2)
    expect(tx.update.mock.calls[0][0].__ref).toBe('chats/new')
    expect(tx.update.mock.calls[0][1].graphSourceGeneration).toEqual({ __increment: 1 })
    expect(tx.update.mock.calls[1]).toEqual([
      { __ref: 'userFacts/user-abc/graphSourceRegistry/chat_new' },
      { generation: { __increment: 1 }, deleted: false },
    ])
    expect(isEncryptedField(payload.text)).toBe(true)
    expect((await decodeMessage('opening', payload, key))?.text).toBe('How was rehearsal?')
    existing = true
    await saveMessage(chat, key, 'opening', 'assistant', 'Duplicate question?')
    existing = false
    parent.lastMessageAt = Timestamp.fromMillis(createdAt.toMillis() + 1000)
    await saveMessage(chat, key, 'opening', 'assistant', 'Late question?')
    expect(tx.set).toHaveBeenCalledTimes(1)
    expect(tx.update).toHaveBeenCalledTimes(2) // retries or ignored opening do not rotate
  })

  it('restores the focal reflection and its original source for a synced Mirror chat', async () => {
    const { conversationContext } = await import('./chatOpening')
    const mirrorId = '2026-12-01_evening'
    const linked = await decodeChat(chat.id, { userId: chat.userId, mirrorId }, key)
    const echo = await encryptField(key, 'Keep playing.', 'dailyEncouragements.text')
    const sources = await encryptField(key, JSON.stringify([{ title: 'Concert', content: 'First recital' }]), 'dailyEncouragementInputs.sources')
    mocks.getDoc.mockResolvedValueOnce({ data: () => ({ text: echo }) }).mockResolvedValueOnce({ data: () => ({ sources }) })
      .mockResolvedValueOnce({ data: () => undefined })
    mocks.getDocs.mockResolvedValue({ docs: [] })
    const context = await conversationContext(linked, key, 'Which concert?')
    expect(context.focalEntry).toContain('Keep playing.')
    expect(context.focalEntry).toContain('First recital')
  })

  it('grounds a follow-up in the biography, profile, memory and a matched passage of an older journal', async () => {
    const { conversationContext } = await import('./chatOpening')
    const past = Timestamp.fromMillis(Date.now() - 10 * 86400_000)
    const content = '🌻'.repeat(600) + 'The violin maker was Mira.'
    const journal = {
      userId: chat.userId, type: 'text', createdAt: past,
      title: await encryptField(key, 'Workshop', AAD.journalsTitle),
      content: await encryptField(key, content, AAD.journalsContent),
    }
    const user = {
      displayName: 'Ada', biography: await encryptField(key, 'I make instruments', AAD.usersBiography),
      profileDetails: { hobbies: await encryptField(key, 'Luthiery', AAD.usersProfileDetail('hobbies')) },
    }
    const fact = {
      meta: await encryptField(key, JSON.stringify({ importance: 5 }), 'userFacts.meta'),
      statement: await encryptField(key, 'I play viola', 'userFacts.statement'),
    }
    mocks.getDoc.mockResolvedValue({ data: () => user })
    mocks.getDocs.mockResolvedValueOnce({ docs: [{ id: 'entry', data: () => journal }] })
      .mockResolvedValueOnce({ docs: [] }).mockResolvedValueOnce({ docs: [{ data: () => fact }] })
    mocks.post.mockResolvedValue({ hits: [{ entryId: 'entry', chunkIndex: 1, score: 0.8 }] })
    const history = [{ id: 'reply', role: 'assistant' as const, text: 'At the recital?', createdAt: new Date() }]
    const ctx = await conversationContext(chat, key, 'Who made the violin?', history)
    expect(ctx).toMatchObject({ name: 'Ada', bio: 'I make instruments', profile: { hobbies: 'Luthiery' }, memoryContext: 'I play viola' })
    expect(ctx.journalContext).toContain('The violin maker was Mira.')
    expect(mocks.post).toHaveBeenCalledTimes(1)
    expect(mocks.post).toHaveBeenCalledWith(
      '/api/rag/search',
      { queryText: 'At the recital? Who made the violin?', topK: 5, scope: 'conversation', excludeThreadId: chat.id },
      expect.any(AbortSignal),
    )
  })

  it('resolves a hit outside the recent context by reading only that entry', async () => {
    const { conversationContext } = await import('./chatOpening')
    const old = {
      userId: chat.userId, type: 'text', createdAt: Timestamp.fromMillis(Date.now() - 900 * 86400_000),
      title: await encryptField(key, 'Workshop', AAD.journalsTitle),
      content: await encryptField(key, 'The violin maker was Mira.', AAD.journalsContent),
    }
    const foreign = { ...old, userId: 'another-account' }
    mocks.getDocs.mockResolvedValue({ docs: [] })
    mocks.getDoc.mockImplementation(async (ref: { __ref: string }) => {
      const data = ref.__ref === 'journals/old-entry' ? old : ref.__ref === 'journals/foreign' ? foreign : undefined
      return { exists: () => !!data, data: () => data }
    })
    mocks.post.mockResolvedValue({ hits: [
      { entryId: 'old-entry', chunkIndex: 0, score: 0.9 },
      { entryId: 'foreign', chunkIndex: 0, score: 0.8 },
      { entryId: 'missing', chunkIndex: 0, score: 0.7 },
      { entryId: 'old-entry', chunkIndex: 9, score: 0.6 },
      { entryId: 'chat:' + chat.id, chunkIndex: 0, score: 0.5 },
    ] })
    const listed = mocks.getDocs.mock.calls.length
    const ctx = await conversationContext(chat, key, 'Who made the violin?')
    expect(ctx.journalContext).toContain('The violin maker was Mira.')
    expect(ctx.journalContext.match(/Workshop/g)).toHaveLength(1)
    const read = mocks.getDoc.mock.calls.map(([ref]) => ref.__ref).filter((ref: string) => ref.startsWith('journals/'))
    expect(read.sort()).toEqual(['journals/foreign', 'journals/missing', 'journals/old-entry'])
    // The bounded recent reads (journals, chats, facts) and nothing more.
    expect(mocks.getDocs.mock.calls.length - listed).toBe(3)
  })

  it('omits retrieved passages on failure, refusal or an unavailable service, with no keyword fallback', async () => {
    const { conversationContext } = await import('./chatOpening')
    const journal = {
      userId: chat.userId, type: 'text', createdAt: Timestamp.fromMillis(Date.now() - 10 * 86400_000),
      title: await encryptField(key, 'Workshop violin', AAD.journalsTitle),
      content: await encryptField(key, 'The violin maker was Mira.', AAD.journalsContent),
    }
    const recent = () => mocks.getDocs.mockReset().mockResolvedValueOnce({ docs: [{ id: 'entry', data: () => journal }] })
      .mockResolvedValue({ docs: [] })

    recent(); mocks.post.mockRejectedValueOnce(new Error('timeout'))
    expect((await conversationContext(chat, key, 'Who made the violin?')).journalContext).toBe('')

    recent(); mocks.post.mockRejectedValueOnce(Object.assign(new Error('consent'), { name: 'ApiError', status: 403 }))
    expect((await conversationContext(chat, key, 'Who made the violin?')).journalContext).toBe('')

    recent(); mocks.post.mockResolvedValueOnce({ available: false, hits: [{ entryId: 'entry', chunkIndex: 0, score: 0.9 }] })
    expect((await conversationContext(chat, key, 'Who made the violin?')).journalContext).toBe('')

    recent(); mocks.post.mockResolvedValueOnce({ hits: [] })
    expect((await conversationContext(chat, key, 'Who made the violin?')).journalContext).toBe('')

    for (const [path] of mocks.post.mock.calls) expect(path).toBe('/api/rag/search')
  })

  it('blocks hosted retrieval when a stale page refers to a local chat', async () => {
    const { conversationContext } = await import('./chatOpening')
    mocks.getDocs.mockResolvedValue({ docs: [] })
    mocks.getDocFromServer.mockResolvedValue({ data: () => ({ userId: chat.userId, localModelID: 'qwen' }) })
    await expect(conversationContext(chat, key, 'Private words')).rejects.toThrow('Conversation unavailable')
    expect(mocks.post).not.toHaveBeenCalled()
  })

  it('keeps only active important fact statements and guards the unlocked key', async () => {
    const { conversationContext } = await import('./chatOpening')
    async function fact(importance: number, statement: string) {
      const data = {
        meta: await encryptField(key, JSON.stringify({ importance }), 'userFacts.meta'),
        statement: await encryptField(key, statement, 'userFacts.statement'),
      }
      return { data: () => data }
    }
    const timestamp = Timestamp.now()
    const parent = {
      userId: chat.userId, kind: 'voice', title: await encryptField(key, 'Practice session', AAD.chatsTitle),
      createdAt: timestamp, lastMessageAt: timestamp,
    }
    const previous = [
      { id: chat.id, data: () => parent },
      { id: 'local-call', data: () => ({ ...parent, localModelID: 'qwen' }) },
      { id: 'other-account', data: () => ({ ...parent, userId: 'another-account' }) },
      { id: 'hosted-call', ref: {}, data: () => parent },
    ]
    const voiceText = await encryptField(key, 'Played at a recital', AAD.messagesText)
    const voiceTurn = { id: 'spoken', data: () => ({ role: 'user', text: voiceText, createdAt: timestamp }) }
    mocks.getDocs.mockResolvedValueOnce({ docs: [] }).mockResolvedValueOnce({ docs: previous })
      .mockResolvedValueOnce({ docs: await Promise.all([fact(3, 'Minor'), fact(7, 'Practice matters')]) })
      .mockResolvedValueOnce({ docs: [voiceTurn] })
    const context = await conversationContext(chat, key)
    expect(context.memoryContext).toBe('Practice matters')
    expect(where).toHaveBeenCalledWith('status', '==', 'active')
    expect(context.recentThreads).toBe('voice: Played at a recital')
    expect(mocks.getDocs).toHaveBeenCalledTimes(4)
    await expect(conversationContext({ ...chat, userId: 'other' }, key)).rejects.toThrow('owner')
    await expect(conversationContext({ ...chat, localModelID: 'local' }, key)).rejects.toThrow('owner')
  })
})
