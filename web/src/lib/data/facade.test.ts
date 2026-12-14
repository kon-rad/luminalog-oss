import 'fake-indexeddb/auto'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

const mocks = vi.hoisted(() => ({
  uid: 'alice' as string | null,
  dek: null as CryptoKey | null,
  journals: {
    createTextEntry: vi.fn(),
    streamEntries: vi.fn(),
    getEntry: vi.fn(),
    updateContent: vi.fn(),
    updateCognitiveMap: vi.fn(),
    applyEntryEdit: vi.fn(),
    setExcludeFromShare: vi.fn(),
    deleteEntry: vi.fn(),
  },
  chats: {
    createChat: vi.fn(),
    takeFreshTextChat: vi.fn(),
    streamChats: vi.fn(),
    streamMessages: vi.fn(),
    updateChatTitle: vi.fn(),
    deleteChat: vi.fn(),
  },
  opening: {
    checkOwner: vi.fn(),
    conversationContext: vi.fn(),
    readHistory: vi.fn(),
    saveMessage: vi.fn(),
  },
  profile: {
    buildUserSeed: vi.fn(),
    ensureUserDocument: vi.fn(),
    streamProfile: vi.fn(),
    recordEntrySaved: vi.fn(),
    recordPromptAnswered: vi.fn(),
  },
}))

vi.mock('@/lib/firebase', () => ({
  auth: {
    get currentUser() {
      return mocks.uid ? { uid: mocks.uid, getIdToken: async () => 'token' } : null
    },
  },
  db: { __db: true },
}))
vi.mock('firebase/auth', () => ({ onAuthStateChanged: vi.fn(() => () => {}) }))
vi.mock('@/lib/crypto/dek', () => ({ getCachedDEK: () => mocks.dek, installDEK: async () => mocks.dek }))
vi.mock('@/lib/firestore/journals', () => mocks.journals)
vi.mock('@/lib/firestore/chats', () => mocks.chats)
vi.mock('@/lib/firestore/chatOpening', () => mocks.opening)
vi.mock('@/lib/firestore/profile', () => mocks.profile)

import type { VaultAccount } from '@/lib/vault/sync/catalogClient'
import { CatalogNetworkError, VaultUnavailableError } from '@/lib/vault/sync/catalogClient'
import { createWorld, type TestWorld } from '@/lib/vault/sync/testing/harness'
import { indexEntryChunks, removeEntryChunks } from '@/lib/search/chunkIndex'
import type { VaultSession } from '@/lib/vault/repo/session'
import { BackendResolver, JournalUnavailableError, isJournalUnavailable } from './backend'
import { setBackendResolver } from './runtime'
import * as journals from './journals'
import * as chats from './chats'
import * as conversation from './conversation'
import * as profile from './profile'
import { journalBackend, subscribeSyncStatus } from './index'

type Answer = 'firestore' | 'vault' | 'network' | '503'

function install(options: { answer: () => Answer; known?: 'vault'; world?: TestWorld; session?: VaultSession }) {
  const known: Record<string, 'vault' | 'firestore'> = options.known ? { alice: options.known } : {}
  const fetchAccount = vi.fn(async () => {
    const answer = options.answer()
    if (answer === 'network') throw new CatalogNetworkError()
    if (answer === '503') throw new VaultUnavailableError()
    if (answer === 'firestore') return { backend: 'firestore' as const, migrationState: 'none' as const }
    return options.world!.catalog.user(options.world!.uid).account as VaultAccount
  })
  const openSession = vi.fn(async () => options.session!)
  const resolver = new BackendResolver({
    currentUid: () => mocks.uid,
    fetchAccount,
    lastKnown: { get: async (uid) => known[uid], set: async (uid, b) => void (known[uid] = b) },
    openSession,
  })
  setBackendResolver(resolver)
  return { fetchAccount, openSession, known }
}

function firestoreSpies() {
  return [mocks.journals, mocks.chats, mocks.opening, mocks.profile].flatMap((m) => Object.values(m))
}

beforeEach(() => {
  mocks.uid = 'alice'
  for (const spy of firestoreSpies()) spy.mockReset()
})
afterEach(() => setBackendResolver(null))

describe('a firestore account', () => {
  it('passes every journal call to the Firestore module with the same arguments and result', async () => {
    const { fetchAccount, openSession } = install({ answer: () => 'firestore' })
    const when = new Date(1_765_900_000_000)
    const generation = { status: 'ready' } as never
    mocks.journals.createTextEntry.mockResolvedValue('entry-1')
    mocks.journals.getEntry.mockResolvedValue({ id: 'entry-1' })

    expect(await journals.createTextEntry({ title: 'T', content: 'C' }, 'entry-1')).toBe('entry-1')
    expect(await journals.getEntry('entry-1')).toEqual({ id: 'entry-1' })
    await journals.updateContent('entry-1', 'new', when)
    await journals.updateCognitiveMap('entry-1', generation)
    await journals.applyEntryEdit('entry-1', 'T2', 'C2', ['title'], when)
    await journals.setExcludeFromShare('entry-1', true)
    await journals.deleteEntry('entry-1')

    expect(mocks.journals.createTextEntry).toHaveBeenCalledWith({ title: 'T', content: 'C' }, 'entry-1')
    expect(mocks.journals.getEntry).toHaveBeenCalledWith('entry-1')
    expect(mocks.journals.updateContent).toHaveBeenCalledWith('entry-1', 'new', when)
    expect(mocks.journals.updateCognitiveMap).toHaveBeenCalledWith('entry-1', generation)
    expect(mocks.journals.applyEntryEdit).toHaveBeenCalledWith('entry-1', 'T2', 'C2', ['title'], when)
    expect(mocks.journals.setExcludeFromShare).toHaveBeenCalledWith('entry-1', true)
    expect(mocks.journals.deleteEntry).toHaveBeenCalledWith('entry-1')
    expect(await journals.loadMoreEntries()).toBe(false)
    // One lookup for all of it, and no vault session was ever opened.
    expect(fetchAccount).toHaveBeenCalledTimes(1)
    expect(openSession).not.toHaveBeenCalled()
  })

  it('passes chat, conversation and profile calls through unchanged', async () => {
    const { openSession } = install({ answer: () => 'firestore' })
    const chat = { id: 'c-1', userId: 'alice' } as never
    const key = {} as CryptoKey
    mocks.chats.createChat.mockResolvedValue('c-1')
    mocks.chats.takeFreshTextChat.mockReturnValue(true)
    mocks.opening.conversationContext.mockResolvedValue({ name: 'A' })
    mocks.opening.readHistory.mockResolvedValue([])
    mocks.profile.ensureUserDocument.mockResolvedValue(true)

    expect(await chats.createChat({ title: 'Talk' })).toBe('c-1')
    expect(chats.takeFreshTextChat('c-1', 'alice')).toBe(true)
    await chats.updateChatTitle('c-1', 'Renamed')
    await chats.deleteChat('c-1')
    expect(await conversation.conversationContext(chat, key, 'hi', [])).toEqual({ name: 'A' })
    expect(await conversation.readHistory(chat, key)).toEqual([])
    await conversation.saveMessage(chat, key, 'm1', 'user', 'hello')
    expect(await profile.ensureUserDocument()).toBe(true)
    await profile.recordEntrySaved(12, new Date(5))
    await profile.recordPromptAnswered()

    expect(mocks.chats.createChat).toHaveBeenCalledWith({ title: 'Talk' })
    expect(mocks.chats.updateChatTitle).toHaveBeenCalledWith('c-1', 'Renamed')
    expect(mocks.chats.deleteChat).toHaveBeenCalledWith('c-1')
    expect(mocks.opening.conversationContext).toHaveBeenCalledWith(chat, key, 'hi', [])
    expect(mocks.opening.readHistory).toHaveBeenCalledWith(chat, key)
    expect(mocks.opening.saveMessage).toHaveBeenCalledWith(chat, key, 'm1', 'user', 'hello')
    expect(mocks.profile.recordEntrySaved).toHaveBeenCalledWith(12, new Date(5))
    expect(mocks.profile.recordPromptAnswered).toHaveBeenCalledTimes(1)
    expect(openSession).not.toHaveBeenCalled()
  })

  it('streams attach to Firestore with the caller\'s own callbacks, and unsubscribe', async () => {
    install({ answer: () => 'firestore' })
    const stop = vi.fn()
    mocks.journals.streamEntries.mockReturnValue(stop)
    mocks.chats.streamChats.mockReturnValue(stop)
    mocks.chats.streamMessages.mockReturnValue(stop)
    mocks.profile.streamProfile.mockReturnValue(stop)
    const onData = vi.fn()
    const onError = vi.fn()

    // First use: the backend is not known yet, so the stream attaches after the lookup.
    const unsubscribe = journals.streamEntries('alice', onData, onError)
    await vi.waitFor(() => expect(mocks.journals.streamEntries).toHaveBeenCalledWith('alice', onData, onError))
    unsubscribe()
    expect(stop).toHaveBeenCalledTimes(1)

    // Known backend: attached in the same tick, like a direct call.
    chats.streamChats('alice', onData, onError)
    expect(mocks.chats.streamChats).toHaveBeenCalledWith('alice', onData, onError)
    chats.streamMessages('c-1', onData, onError)
    expect(mocks.chats.streamMessages).toHaveBeenCalledWith('c-1', onData, onError)
    profile.streamProfile('alice', onData)
    expect(mocks.profile.streamProfile).toHaveBeenCalledWith('alice', onData)
    expect(onError).not.toHaveBeenCalled()
  })

  it('a stream cancelled before the lookup finishes never attaches', async () => {
    install({ answer: () => 'firestore' })
    const unsubscribe = journals.streamEntries('alice', vi.fn())
    unsubscribe()
    await journalBackend()
    await Promise.resolve()
    expect(mocks.journals.streamEntries).not.toHaveBeenCalled()
  })

  it('an account never seen on the vault keeps working on Firestore when the account route fails', async () => {
    install({ answer: () => 'network' })
    mocks.journals.createTextEntry.mockResolvedValue('entry-1')
    expect(await journals.createTextEntry({ title: 'T', content: 'C' })).toBe('entry-1')
    expect(await journalBackend()).toEqual({ kind: 'firestore' })
  })
})

describe('a vault account', () => {
  it('reads and writes through the vault and never touches the Firestore journal modules', async () => {
    const world = await createWorld({ uid: 'alice' })
    const device = world.device('web')
    mocks.dek = world.dek
    const { known } = install({ answer: () => 'vault', world, session: device.session })

    const id = await journals.createTextEntry({ title: 'Vault', content: 'kept in the vault' })
    expect((await journals.getEntry(id))?.content).toBe('kept in the vault')
    await journals.applyEntryEdit(id, 'Vault', 'edited', ['content'])
    await journals.setExcludeFromShare(id, true)
    const seen: unknown[][] = []
    const stop = journals.streamEntries('alice', (entries) => seen.push(entries))
    await vi.waitFor(() => expect(seen.at(-1)).toHaveLength(1))
    stop()

    const chatId = await chats.createChat({ title: 'Talk' })
    expect(chats.takeFreshTextChat(chatId, 'alice')).toBe(true)
    const chat = (await chats.getChat(chatId))!
    mocks.opening.checkOwner.mockImplementation(() => {})
    await conversation.saveMessage(chat, world.dek, 'm1', 'user', 'hello')
    expect((await conversation.readHistory(chat, world.dek)).map((m) => m.text)).toEqual(['hello'])
    await chats.updateChatTitle(chatId, 'Renamed')
    await device.session.engine.drain()
    expect(device.session.engine.status).toMatchObject({ phase: 'idle', pending: 0 })
    expect(world.catalog.user('alice').items.get(id)?.deleted).toBe(false)

    await chats.deleteChat(chatId)
    await journals.deleteEntry(id)
    expect(await journals.getEntry(id)).toBeNull()

    expect(known.alice).toBe('vault')
    for (const spy of [...Object.values(mocks.journals), mocks.chats.createChat, mocks.chats.streamChats,
      mocks.chats.updateChatTitle, mocks.chats.deleteChat, mocks.opening.saveMessage, mocks.opening.readHistory]) {
      expect(spy).not.toHaveBeenCalled()
    }
  })

  it('indexes a committed entry for search and removes a deleted one, without the Firestore module', async () => {
    const fetchMock = vi.fn(async () => new Response('{"ok":true}', { status: 200 }))
    vi.stubGlobal('fetch', fetchMock)
    try {
      const world = await createWorld({ uid: 'alice' })
      // The wiring of the browser session: the chunk index bound to the session's account.
      world.searchIndex = {
        index: (entryId, content, createdAt) => indexEntryChunks(entryId, content, createdAt, 'alice'),
        remove: (entryId) => removeEntryChunks(entryId, 'alice'),
      }
      const device = world.device('web')
      mocks.dek = world.dek
      install({ answer: () => 'vault', world, session: device.session })
      const createdAt = new Date('2026-07-10T12:00:00Z')
      const sent = () => (fetchMock.mock.calls as unknown as [string, RequestInit][]).map(([path, init]) => `${init.method} ${path}`)

      const id = await journals.createTextEntry({ title: 'T', content: 'two words', createdAt })
      expect(fetchMock).not.toHaveBeenCalled()
      await device.session.engine.drain()
      await vi.waitFor(() => expect(sent()).toEqual(['PUT /api/rag/index']))
      const [, init] = fetchMock.mock.calls[0] as unknown as [string, RequestInit]
      expect(JSON.parse(init.body as string)).toEqual({ entryId: id, type: 'text', dayIndex: 20644, wordCount: 2, chunks: ['two words'] })

      // A refusal (no consent, no plan) is final: the edit is saved, one request, no retry.
      fetchMock.mockResolvedValueOnce(new Response('{"error":"AI data-sharing consent required"}', { status: 403 }))
      await journals.updateContent(id, 'three more words')
      await device.session.engine.drain()
      await vi.waitFor(() => expect(sent()).toHaveLength(2))
      expect((await journals.getEntry(id))?.content).toBe('three more words')
      await device.session.engine.drain()

      await journals.deleteEntry(id)
      await device.session.engine.drain()
      await vi.waitFor(() => expect(sent()).toEqual(['PUT /api/rag/index', 'PUT /api/rag/index', `DELETE /api/rag/${id}`]))

      // Another user signs in before a staged entry commits: nothing is sent for it.
      await journals.createTextEntry({ title: 'T', content: 'private words' })
      mocks.uid = 'bob'
      await device.session.engine.drain()
      await new Promise((r) => setTimeout(r, 20))
      expect(sent()).toHaveLength(3)
      for (const spy of Object.values(mocks.journals)) expect(spy).not.toHaveBeenCalled()
    } finally {
      vi.unstubAllGlobals()
    }
  })

  it('counters and the user document stay on Firestore', async () => {
    const world = await createWorld({ uid: 'alice' })
    install({ answer: () => 'vault', world, session: world.device('web').session })
    await journalBackend()
    await profile.recordEntrySaved(3, new Date(1))
    await profile.recordPromptAnswered()
    await profile.ensureUserDocument()
    expect(mocks.profile.recordEntrySaved).toHaveBeenCalledTimes(1)
    expect(mocks.profile.recordPromptAnswered).toHaveBeenCalledTimes(1)
    expect(mocks.profile.ensureUserDocument).toHaveBeenCalledTimes(1)
  })

  it('reports sync state to the UI, including why writing stopped', async () => {
    const world = await createWorld({ uid: 'alice' })
    const device = world.device('web')
    install({ answer: () => 'vault', world, session: device.session })
    const seen: string[] = []
    const stop = subscribeSyncStatus((s) => seen.push(`${s.phase}:${s.block ?? ''}:${s.pending}`))
    await vi.waitFor(() => expect(seen.length).toBeGreaterThan(0))
    world.catalog.patchAccount('alice', { minFormatVersion: 2 })
    await journals.createTextEntry({ title: 'T', content: 'kept' })
    await device.session.engine.drain()
    expect(seen.at(-1)).toBe('blocked:client_update_required:1')
    stop()
  })

  for (const [name, answer, reason] of [
    ['cannot be reached', 'network', 'unreachable'],
    ['answers 503', '503', 'vault_unavailable'],
    ['no longer knows the account', 'firestore', 'account_missing'],
  ] as const) {
    it(`does not fall back to Firestore when the account route ${name}`, async () => {
      const { openSession } = install({ answer: () => answer, known: 'vault' })
      const chat = { id: 'c-1', userId: 'alice' } as never

      const calls: Promise<unknown>[] = [
        journals.createTextEntry({ title: 'T', content: 'C' }),
        journals.getEntry('entry-1'),
        journals.updateContent('entry-1', 'x'),
        journals.updateCognitiveMap('entry-1', {} as never),
        journals.applyEntryEdit('entry-1', 'T', 'C', ['title']),
        journals.setExcludeFromShare('entry-1', true),
        journals.deleteEntry('entry-1'),
        journals.loadMoreEntries(),
        chats.createChat({}),
        chats.getChat('c-1'),
        chats.updateChatTitle('c-1', 'x'),
        chats.deleteChat('c-1'),
        chats.loadMoreChats(),
        conversation.conversationContext(chat, {} as CryptoKey),
        conversation.readHistory(chat, {} as CryptoKey),
        conversation.saveMessage(chat, {} as CryptoKey, 'm1', 'user', 'x'),
      ]
      for (const call of calls) {
        const error = await call.then(() => null, (e: unknown) => e)
        expect(error).toBeInstanceOf(JournalUnavailableError)
        expect(isJournalUnavailable(error)).toBe(true)
        expect((error as JournalUnavailableError).reason).toBe(reason)
      }

      const errors: unknown[] = []
      const data = vi.fn()
      journals.streamEntries('alice', data, (e) => errors.push(e))
      journals.streamEntry('entry-1', data, (e) => errors.push(e))
      chats.streamChats('alice', data, (e) => errors.push(e))
      chats.streamMessages('c-1', data, (e) => errors.push(e))
      await vi.waitFor(() => expect(errors).toHaveLength(4))
      expect(errors.every(isJournalUnavailable)).toBe(true)
      expect(data).not.toHaveBeenCalled()

      expect(await journalBackend()).toEqual({ kind: 'unavailable', reason })
      expect(openSession).not.toHaveBeenCalled()
      for (const spy of [...Object.values(mocks.journals), ...Object.values(mocks.chats), ...Object.values(mocks.opening)]) {
        expect(spy).not.toHaveBeenCalled()
      }
    })
  }

  it('an unavailable vault account still shows identity from the user document, without frozen personal text', async () => {
    install({ answer: () => 'network', known: 'vault' })
    let push: (p: unknown) => void = () => {}
    mocks.profile.streamProfile.mockImplementation((_uid: string, onData: (p: unknown) => void) => {
      push = onData
      return () => {}
    })
    const seen: any[] = []
    profile.streamProfile('alice', (p) => seen.push(p))
    push({ displayName: 'Alice', biography: 'frozen copy', timezone: 'UTC' })
    await vi.waitFor(() => expect(seen).toHaveLength(1))
    expect(seen[0].displayName).toBe('Alice')
    expect(seen[0].biography).toBe('')
  })
})
