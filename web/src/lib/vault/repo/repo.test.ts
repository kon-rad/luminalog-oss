import 'fake-indexeddb/auto'
import { describe, expect, it, vi } from 'vitest'
import { encryptLLM1, readVault, seal, sha256Hex, type VaultRecord } from '@argo/vault'
import type { Chat, JournalEntry } from '@/lib/firestore/models'
import { closeSyncConnections, PendingOperationStore } from '../sync/pendingStore'
import { FakeCatalog } from '../sync/testing/fakeCatalog'
import { createWorld } from '../sync/testing/harness'
import { vaultChats, vaultJournals, vaultMedia, vaultMemories, vaultProfile, vaultReports } from './index'
import { BoundedCache } from './sessionCache'
import { compareIds } from './order'

function nextValue<T>(subscribe: (onData: (value: T) => void, onError: (e: unknown) => void) => () => void, until: (value: T) => boolean): Promise<T> {
  return new Promise<T>((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error('stream did not reach the expected state')), 2000)
    const stop = subscribe(
      (value) => {
        if (!until(value)) return
        clearTimeout(timer)
        queueMicrotask(() => stop())
        resolve(value)
      },
      (e) => {
        clearTimeout(timer)
        reject(e)
      },
    )
  })
}

describe('timeline', () => {
  it('pages 20 at a time, newest first, with one batch of storage reads per page', async () => {
    const world = await createWorld()
    const a = world.device('a')
    const ids: string[] = []
    for (let i = 0; i < 45; i++) ids.push(await vaultJournals.createTextEntry(a.session, { title: `T${i}`, content: `entry ${i}` }))
    await a.session.engine.drain()

    const b = world.device('b')
    await b.session.start()
    const first = await b.session.reader.timeline('entry')
    expect(first.records.map((r) => r.id)).toEqual(ids.slice(25).reverse())
    expect(first.next).not.toBeNull()
    const second = await b.session.reader.timeline('entry', first.next)
    expect(second.records.map((r) => r.id)).toEqual(ids.slice(5, 25).reverse())
    const third = await b.session.reader.timeline('entry', second.next)
    expect(third.records.map((r) => r.id)).toEqual(ids.slice(0, 5).reverse())
    expect(third.next).toBeNull()

    // A page already shown is served from the session cache: no storage read.
    const before = b.store.gets
    await b.session.reader.timeline('entry')
    expect(b.store.gets).toBe(before)
  })

  it('pages entries with equal timestamps without skipping or repeating any', async () => {
    const world = await createWorld()
    // Every entry gets the same creation time: only the ID orders them.
    world.clock = () => 1_765_900_000_000
    const a = world.device('a')
    const ids: string[] = []
    for (let i = 0; i < 47; i++) ids.push(await vaultJournals.createTextEntry(a.session, { title: 'T', content: `entry ${i}` }))
    await a.session.engine.drain()

    const b = world.device('b')
    await b.session.start()
    const seen: string[] = []
    let before: string | null = null
    let pages = 0
    do {
      const page = await b.session.reader.timeline('entry', before)
      expect(page.records.length).toBeLessThanOrEqual(20)
      seen.push(...page.records.map((r) => r.id))
      before = page.next
      pages++
    } while (before)
    expect(pages).toBe(3)
    expect(new Set(seen).size).toBe(47)
    expect(seen).toEqual([...ids].sort((x, y) => compareIds(y, x)))
  })

  it('a stream shows page one, then more on request, and updates after a remote change', async () => {
    const world = await createWorld()
    const a = world.device('a')
    for (let i = 0; i < 25; i++) await vaultJournals.createTextEntry(a.session, { title: `T${i}`, content: `entry ${i}` })
    await a.session.engine.drain()
    const b = world.device('b')
    await b.session.start()

    const pages: JournalEntry[][] = []
    const stop = vaultJournals.streamEntries(b.session, world.uid, (entries) => pages.push(entries))
    await expect.poll(() => pages.at(-1)?.length).toBe(20)
    expect(pages.at(-1)![0]!.content).toBe('entry 24')
    expect(vaultJournals.loadMoreEntries(b.session)).toBe(true)
    await expect.poll(() => pages.at(-1)?.length).toBe(25)
    expect(vaultJournals.loadMoreEntries(b.session)).toBe(false)

    // Another device adds an entry; the next sync brings it in.
    await vaultJournals.createTextEntry(a.session, { title: 'New', content: 'from a' })
    await a.session.engine.drain()
    await b.session.refresh()
    await expect.poll(() => pages.at(-1)?.[0]?.content).toBe('from a')
    stop()
  })

  it('shows an entry the moment it is saved, before anything is uploaded, and after a reload', async () => {
    const world = await createWorld()
    const a = world.device('a')
    await a.session.start()
    world.catalog.patchAccount(world.uid, { writesPaused: true })
    const id = await vaultJournals.createTextEntry(a.session, { title: 'Draft', content: 'not uploaded yet' })
    await a.session.engine.drain()
    expect(a.store.puts).toEqual([])
    const listed = await nextValue<JournalEntry[]>(
      (onData, onError) => vaultJournals.streamEntries(a.session, world.uid, onData, onError),
      (entries) => entries.length === 1,
    )
    expect(listed[0]).toMatchObject({ id, title: 'Draft', content: 'not uploaded yet', userId: world.uid })

    a.session.dispose()
    await closeSyncConnections()
    const again = world.device('a')
    await again.session.start()
    expect((await vaultJournals.getEntry(again.session, id))?.content).toBe('not uploaded yet')
    expect(again.session.engine.status).toMatchObject({ block: 'writes_paused', pending: 1 })
  })

  it('rejects a stream opened for another account', async () => {
    const world = await createWorld()
    const a = world.device('a')
    const errors: unknown[] = []
    vaultJournals.streamEntries(a.session, 'someone-else', () => {}, (e) => errors.push(e))
    expect(errors).toHaveLength(1)
  })
})

describe('journal entries', () => {
  it('round-trips the operations the Firestore module has', async () => {
    const world = await createWorld()
    const a = world.device('a')
    const id = await vaultJournals.createTextEntry(a.session, { title: 'Morning', content: 'two words', promptText: 'How are you?' })
    await a.session.engine.drain()
    let entry = (await vaultJournals.getEntry(a.session, id))!
    expect(entry).toMatchObject({ id, userId: world.uid, type: 'text', title: 'Morning', content: 'two words', wordCount: 2 })

    await vaultJournals.updateContent(a.session, id, 'three words now', new Date(1_765_900_000_000))
    await vaultJournals.setExcludeFromShare(a.session, id, true)
    await vaultJournals.applyEntryEdit(a.session, id, 'Evening', 'three words now', ['title'])
    await a.session.engine.drain()
    expect(a.session.engine.status).toMatchObject({ phase: 'idle', pending: 0 })

    const b = world.device('b')
    await b.session.start()
    entry = (await vaultJournals.getEntry(b.session, id))!
    expect(entry).toMatchObject({ title: 'Evening', content: 'three words now', wordCount: 3, excludeFromShare: true })

    await vaultJournals.deleteEntry(b.session, id)
    expect(await vaultJournals.getEntry(b.session, id)).toBeNull()
    await b.session.engine.drain()
    await a.session.reader.sync()
    expect(await vaultJournals.getEntry(a.session, id)).toBeNull()
    await expect(vaultJournals.updateContent(a.session, id, 'x')).rejects.toThrow()
    // Nothing in the vault is readable without the key.
    const text = new TextDecoder().decode(
      (await Promise.all((await world.storage.list('vault/')).map((k) => world.storage.get(k)))).reduce(
        (all, o) => new Uint8Array([...all, ...o!.bytes]),
        new Uint8Array(),
      ),
    )
    expect(text).not.toContain('three words now')
    expect(text).not.toContain('Evening')
  })

  it('creating with an existing ID updates that entry instead of adding one (retry of a save)', async () => {
    const world = await createWorld()
    const a = world.device('a')
    const id = await vaultJournals.createTextEntry(a.session, { title: 'T', content: 'first' }, '11111111-1111-4111-8111-111111111111')
    await vaultJournals.createTextEntry(a.session, { title: 'T', content: 'second' }, id)
    await a.session.engine.drain()
    const head = await readVault(world.storage, world.dek)
    expect([...head.state.latest.values()].filter((r) => (r as VaultRecord).t === 'entry')).toHaveLength(1)
    expect((await vaultJournals.getEntry(a.session, id))?.content).toBe('second')
  })

  it('reports a live entry to a single-entry stream and null once it is deleted', async () => {
    const world = await createWorld()
    const a = world.device('a')
    const id = await vaultJournals.createTextEntry(a.session, { title: 'T', content: 'here' })
    const seen: (JournalEntry | null)[] = []
    const stop = vaultJournals.streamEntry(a.session, id, (entry) => seen.push(entry))
    await expect.poll(() => seen.at(-1)?.content).toBe('here')
    await vaultJournals.deleteEntry(a.session, id)
    await expect.poll(() => seen.at(-1)).toBeNull()
    stop()
  })
})

describe('search index', () => {
  function recordingIndex() {
    const calls: string[] = []
    return {
      calls,
      index: vi.fn(async (entryId: string, content: string, createdAt: Date) => {
        calls.push(`index ${entryId} ${content} ${createdAt.getTime()}`)
      }),
      remove: vi.fn(async (entryId: string) => {
        calls.push(`remove ${entryId}`)
      }),
    }
  }

  it('indexes an entry once its create or content edit is committed, and never for other edits', async () => {
    const world = await createWorld()
    const index = (world.searchIndex = recordingIndex())
    const a = world.device('a')
    const createdAt = new Date(1_765_700_000_000)

    const id = await vaultJournals.createTextEntry(a.session, { title: 'T', content: 'first words', createdAt })
    // Staged only: the server could not serve search hits for it yet.
    await new Promise((r) => setTimeout(r, 10))
    expect(index.calls).toEqual([])
    await a.session.engine.drain()
    await vi.waitFor(() => expect(index.calls).toEqual([`index ${id} first words ${createdAt.getTime()}`]))

    // A save of the same draft again, a content edit and a full edit each index the new text.
    await vaultJournals.createTextEntry(a.session, { title: 'T', content: 'saved again' }, id)
    await a.session.engine.drain()
    await vaultJournals.updateContent(a.session, id, 'edited words')
    await a.session.engine.drain()
    await vaultJournals.applyEntryEdit(a.session, id, 'T2', 'edited twice', ['title', 'content'], new Date(world.clock()))
    await a.session.engine.drain()
    await vi.waitFor(() => expect(index.calls).toHaveLength(4))
    expect(index.calls.slice(1)).toEqual([
      `index ${id} saved again ${createdAt.getTime()}`,
      `index ${id} edited words ${createdAt.getTime()}`,
      `index ${id} edited twice ${createdAt.getTime()}`,
    ])

    // A title-only edit, the share switch and a cognitive map leave the index alone.
    await vaultJournals.applyEntryEdit(a.session, id, 'T3', 'edited twice', ['title'])
    await vaultJournals.setExcludeFromShare(a.session, id, true)
    await a.session.engine.drain()
    await new Promise((r) => setTimeout(r, 10))
    expect(index.calls).toHaveLength(4)
    expect(index.remove).not.toHaveBeenCalled()
  })

  it('removes an entry from the index once its delete is committed', async () => {
    const world = await createWorld()
    const index = (world.searchIndex = recordingIndex())
    const a = world.device('a')
    const id = await vaultJournals.createTextEntry(a.session, { title: 'T', content: 'short lived' })
    await a.session.engine.drain()
    await vi.waitFor(() => expect(index.calls).toHaveLength(1))

    await vaultJournals.deleteEntry(a.session, id)
    await new Promise((r) => setTimeout(r, 10))
    expect(index.remove).not.toHaveBeenCalled()
    await a.session.engine.drain()
    await vi.waitFor(() => expect(index.calls.at(-1)).toBe(`remove ${id}`))
  })

  it('an entry deleted before its edit commits is not indexed again', async () => {
    const world = await createWorld()
    const index = (world.searchIndex = recordingIndex())
    const a = world.device('a')
    const id = await vaultJournals.createTextEntry(a.session, { title: 'T', content: 'one' })
    await a.session.engine.drain()
    await vi.waitFor(() => expect(index.calls).toHaveLength(1))

    await vaultJournals.updateContent(a.session, id, 'two')
    await vaultJournals.deleteEntry(a.session, id)
    await a.session.engine.drain()
    await vi.waitFor(() => expect(index.calls.at(-1)).toBe(`remove ${id}`))
    await new Promise((r) => setTimeout(r, 10))
    expect(index.calls.filter((c) => c.startsWith('index'))).toHaveLength(1)
  })

  it('a failing index never fails or delays the save, and is not retried', async () => {
    const world = await createWorld()
    const index = recordingIndex()
    index.index.mockRejectedValue(new Error('index down'))
    index.remove.mockRejectedValue(new Error('index down'))
    world.searchIndex = index
    const a = world.device('a')

    const id = await vaultJournals.createTextEntry(a.session, { title: 'T', content: 'kept' })
    await a.session.engine.drain()
    await vi.waitFor(() => expect(index.index).toHaveBeenCalledTimes(1))
    expect((await vaultJournals.getEntry(a.session, id))?.content).toBe('kept')
    await vaultJournals.deleteEntry(a.session, id)
    await a.session.engine.drain()
    await vi.waitFor(() => expect(index.remove).toHaveBeenCalledTimes(1))
    // Later passes do not try again.
    await a.session.engine.drain()
    await new Promise((r) => setTimeout(r, 10))
    expect(index.index).toHaveBeenCalledTimes(1)
    expect(index.remove).toHaveBeenCalledTimes(1)
    expect(a.session.engine.status).toMatchObject({ phase: 'idle', pending: 0 })
  })

  it('a session closed before the commit (sign-out, account switch) indexes nothing', async () => {
    const world = await createWorld()
    const index = (world.searchIndex = recordingIndex())
    const a = world.device('a', 'search-index-switch')
    await vaultJournals.createTextEntry(a.session, { title: 'T', content: 'staged' })
    a.session.dispose()

    // The same device later commits the staged entry in a new session.
    const again = world.device('a', 'search-index-switch')
    await again.session.start()
    expect(again.session.engine.status.pending).toBe(0)
    await new Promise((r) => setTimeout(r, 10))
    expect(index.calls).toEqual([])
  })
})

describe('conversations and messages', () => {
  it('creates a conversation, stores turns once per ID, and reads them back in order', async () => {
    const world = await createWorld()
    const a = world.device('a')
    const chatId = await vaultChats.createChat(a.session, { title: 'Talk', journalId: 'j-1' })
    expect(vaultChats.takeFreshTextChat(chatId, world.uid)).toBe(true)
    expect(vaultChats.takeFreshTextChat(chatId, world.uid)).toBe(false)
    const chat = (await vaultChats.getChat(a.session, chatId))!
    expect(chat).toMatchObject({ id: chatId, userId: world.uid, title: 'Talk', journalId: 'j-1' })

    await vaultChats.saveMessage(a.session, chat, world.dek, 'm1', 'user', 'hello')
    await vaultChats.saveMessage(a.session, chat, world.dek, 'm2', 'assistant', 'hi there')
    // A retry of the same turn keeps the original text and time.
    await vaultChats.saveMessage(a.session, chat, world.dek, 'm1', 'user', 'hello again')
    await a.session.engine.drain()
    expect(a.session.engine.status).toMatchObject({ phase: 'idle', pending: 0 })

    const b = world.device('b')
    await b.session.start()
    const messages = await vaultChats.listMessages(b.session, chatId, true)
    expect(messages.map((m) => [m.id, m.role, m.text])).toEqual([
      ['m1', 'user', 'hello'],
      ['m2', 'assistant', 'hi there'],
    ])
    const chats = await nextValue<Chat[]>(
      (onData, onError) => vaultChats.streamChats(b.session, world.uid, onData, onError),
      (list) => list.length === 1,
    )
    expect(chats[0]!.title).toBe('Talk')

    await vaultChats.updateChatTitle(b.session, chatId, 'Renamed')
    await b.session.engine.drain()
    await a.session.reader.sync()
    expect((await vaultChats.getChat(a.session, chatId))?.title).toBe('Renamed')
  })

  it('splits a long conversation into batches of 50 and reads all of it', async () => {
    const world = await createWorld()
    const a = world.device('a')
    const chatId = await vaultChats.createChat(a.session, {})
    const chat = (await vaultChats.getChat(a.session, chatId))!
    for (let i = 0; i < 120; i++) {
      await vaultChats.saveMessage(a.session, chat, world.dek, `m${String(i).padStart(3, '0')}`, i % 2 ? 'assistant' : 'user', `turn ${i}`)
    }
    await a.session.engine.drain()
    const head = await readVault(world.storage, world.dek)
    const batches = [...head.state.latest.values()].filter((r) => (r as VaultRecord).t === 'messages')
    expect(batches).toHaveLength(3)
    const b = world.device('b')
    await b.session.start()
    const messages = await vaultChats.listMessages(b.session, chatId, true)
    expect(messages.map((m) => m.text)).toEqual(Array.from({ length: 120 }, (_, i) => `turn ${i}`))
  })

  it('deleting a conversation removes its messages everywhere and a late turn does not bring it back', async () => {
    const world = await createWorld()
    const a = world.device('a')
    const chatId = await vaultChats.createChat(a.session, { title: 'Gone' })
    const chat = (await vaultChats.getChat(a.session, chatId))!
    await vaultChats.saveMessage(a.session, chat, world.dek, 'm1', 'user', 'hello')
    await a.session.engine.drain()
    const b = world.device('b')
    await b.session.start()
    const chatOnB = (await vaultChats.getChat(b.session, chatId))!
    await a.session.engine.head(true)
    await b.session.engine.head(true)

    await vaultChats.deleteChat(a.session, chatId)
    await vaultChats.saveMessage(b.session, chatOnB, world.dek, 'm2', 'user', 'typed while it was deleted')
    await a.session.engine.drain()
    await b.session.engine.drain()
    expect(b.session.engine.status).toMatchObject({ phase: 'idle', pending: 0 })

    const head = await readVault(world.storage, world.dek)
    expect((head.state.latest.get(chatId) as VaultRecord).t).toBe('tombstone')
    expect(head.state.ignored).toEqual([])
    await a.session.reader.sync()
    expect(await vaultChats.getChat(a.session, chatId)).toBeNull()
    // The typed turn is kept in a new conversation, not lost and not put back.
    const live = [...head.state.latest.values()].filter((r) => (r as VaultRecord).t === 'conversation')
    expect(live).toHaveLength(1)
    expect(live[0]!.id).not.toBe(chatId)
  })
})

describe('profile, reports, memories and media', () => {
  it('reads generic records by their IDs and tolerates their absence', async () => {
    const world = await createWorld()
    const a = world.device('a')
    await a.session.start()
    expect(await vaultProfile.getPersonalProfile(a.session)).toEqual({})
    expect(await vaultReports.getDailyReport(a.session, '2026-12-01')).toBeNull()
    expect(await vaultMemories.listMemories(a.session)).toEqual([])

    const upsert = (result: Record<string, unknown>) => ({
      kind: 'upsert' as const,
      id: result.id as string,
      itemType: result.t as string,
      baseRev: null,
      result: { createdAtMs: 1, updatedAtMs: 1, meta: {}, ...result } as never,
      patch: null,
      onDivergence: 'overwrite' as const,
      contentFields: [],
      baseFields: {},
    })
    await a.session.engine.enqueue([
      upsert({ t: 'profile', id: 'profile', fields: { biography: await seal(world.dek, 'I write.', 'users.biography') } }),
      upsert({
        t: 'report',
        id: 'report:daily:2026-12-01',
        kind: 'daily',
        fields: { summary: await seal(world.dek, 'A calm day.', 'dailyReports.summary') },
      }),
      upsert({
        t: 'memory',
        id: 'fact-1',
        fields: {
          subject: await seal(world.dek, 'running', 'facts.subject'),
          statement: await seal(world.dek, 'Runs every morning.', 'facts.statement'),
          meta: await seal(world.dek, JSON.stringify({ importance: 9 }), 'facts.meta'),
        },
        meta: { status: 'active' },
      }),
    ])
    await a.session.engine.drain()
    expect(a.session.engine.status).toMatchObject({ phase: 'idle', pending: 0 })
    const b = world.device('b')
    await b.session.start()
    expect((await vaultProfile.getPersonalProfile(b.session)).biography).toBe('I write.')
    expect((await vaultReports.getDailyReport(b.session, '2026-12-01'))?.fields.summary).toBe('A calm day.')
    expect(await vaultMemories.listMemories(b.session)).toMatchObject([
      { id: 'fact-1', subject: 'running', statement: 'Runs every morning.', importance: 9 },
    ])
  })

  it('finds a daily report by its date when the record ID carries the generation time', async () => {
    const world = await createWorld()
    const a = world.device('a')
    await a.session.start()
    const report = async (id: string, kind: string, text: string) => ({
      kind: 'upsert' as const,
      id,
      itemType: 'report',
      baseRev: null,
      result: {
        t: 'report', id, kind, createdAtMs: 1, updatedAtMs: 1, meta: {},
        fields: { insights: await seal(world.dek, text, 'dailyReports.insights') },
      } as never,
      patch: null,
      onDivergence: 'overwrite' as const,
      contentFields: [],
      baseFields: {},
    })
    // The IDs the iOS app and the migrator write: report:daily:<date>_<millis>.
    await a.session.engine.enqueue([
      await report('report:daily:2026-12-02_1764662400000', 'daily', 'morning'),
      await report('report:daily:2026-12-02_1764698400000', 'daily', 'evening'),
      await report('report:daily:2026-12-02_999', 'daily', 'short suffix'),
      await report('report:daily:2026-12-03_1764748800000', 'daily', 'next day'),
      await report('report:daily:2026-12-04', 'daily', 'date only'),
      await report('report:daily:2026-12-04_1764835200000', 'daily', 'date and time'),
      // Same date in the ID, other kinds: never returned as a daily report.
      await report('report:encouragement:2026-12-02_1', 'encouragement', 'encouragement'),
      await report('report:mirror-inputs:2026-12-02', 'mirror-inputs', 'inputs'),
    ])
    // Still pending on this device: found through the overlay.
    expect((await vaultReports.getDailyReport(a.session, '2026-12-02'))?.fields.insights).toBe('evening')
    await a.session.engine.drain()
    expect(a.session.engine.status).toMatchObject({ phase: 'idle', pending: 0 })

    const b = world.device('b')
    await b.session.start()
    const found = await vaultReports.getDailyReport(b.session, '2026-12-02')
    expect(found).toMatchObject({ id: 'report:daily:2026-12-02_1764698400000', kind: 'daily' })
    expect(found?.fields.insights).toBe('evening')
    expect((await vaultReports.getDailyReport(b.session, '2026-12-03'))?.fields.insights).toBe('next day')
    // A timed report is newer than one named by the date alone.
    expect((await vaultReports.getDailyReport(b.session, '2026-12-04'))?.fields.insights).toBe('date and time')
    expect(await vaultReports.getDailyReport(b.session, '2026-12-05')).toBeNull()
    // A date prefix is not a match: 2026-12-0 must not find 2026-12-02.
    expect(await vaultReports.getDailyReport(b.session, '2026-12-0')).toBeNull()
  })

  it('fetches an original on demand and thumbnails in one batch', async () => {
    const world = await createWorld()
    const a = world.device('a')
    const put = async (bytes: Uint8Array) => {
      const sealed = await encryptLLM1(world.dek, bytes)
      const hash = await sha256Hex(sealed)
      const ref = `vault/objects/${hash.slice(0, 2)}/${hash}`
      await world.storage.put(ref, sealed)
      return ref
    }
    const original = await put(new Uint8Array([1, 2, 3, 4]))
    const thumb1 = await put(new Uint8Array([5]))
    const thumb2 = await put(new Uint8Array([6]))
    expect(Array.from(await vaultMedia.fetchMedia(a.session, original))).toEqual([1, 2, 3, 4])
    const thumbs = await vaultMedia.fetchThumbnails(a.session, [thumb1, thumb2, thumb1])
    expect([...thumbs.keys()].sort()).toEqual([thumb1, thumb2].sort())
    await expect(vaultMedia.fetchMedia(a.session, 'users/other/vault/current')).rejects.toThrow()
    await expect(vaultMedia.fetchMedia(a.session, `vault/objects/00/${'0'.repeat(64)}`)).rejects.toThrow()
  })
})

describe('session memory', () => {
  it('bounds the cache by count and by weight, dropping the least recently used', () => {
    const cache = new BoundedCache<string, string>(3, 10, (v) => v.length)
    cache.set('a', 'aa')
    cache.set('b', 'bb')
    cache.set('c', 'cc')
    expect(cache.get('a')).toBe('aa')
    cache.set('d', 'dd')
    expect(cache.has('b')).toBe(false)
    expect(cache.size).toBe(3)
    cache.set('e', 'eeeeeee')
    expect(cache.weight).toBeLessThanOrEqual(10)
    expect(cache.has('e')).toBe(true)
    // One value larger than the whole budget is not kept.
    cache.set('big', 'x'.repeat(11))
    expect(cache.has('big')).toBe(false)
  })

  it('keeps decrypted content within its budget and drops it when the session closes', async () => {
    const world = await createWorld()
    const a = world.device('a')
    for (let i = 0; i < 30; i++) await vaultJournals.createTextEntry(a.session, { title: `T${i}`, content: 'word '.repeat(50) })
    await a.session.engine.drain()
    const b = world.device('b')
    await b.session.start()
    const list = await nextValue<JournalEntry[]>(
      (onData, onError) => vaultJournals.streamEntries(b.session, world.uid, onData, onError),
      (entries) => entries.length === 20,
    )
    expect(list).toHaveLength(20)
    expect(b.session.decoded.size).toBeGreaterThan(0)
    expect(b.session.decoded.size).toBeLessThanOrEqual(600)
    expect(b.session.reader.stats().records).toBeGreaterThan(0)
    b.session.dispose()
    expect(b.session.decoded.size).toBe(0)
    expect(b.session.reader.stats()).toEqual({ records: 0, recordBytes: 0, refs: 0 })
    // Nothing decrypted was written to the device: only the queue database exists and it is empty.
    expect(await b.session.pending.count()).toBe(0)
  })
})

describe('account switch on one device', () => {
  it('discards nothing and shows nothing of one account to the other', async () => {
    const catalog = new FakeCatalog()
    const alice = await createWorld({ uid: 'alice', catalog, seed: 1 })
    const bob = await createWorld({ uid: 'bob', catalog, seed: 2 })
    const DB = 'shared-browser-profile'

    // Alice writes while her vault refuses writes, then signs out.
    const a1 = alice.device('laptop', DB)
    await a1.session.start()
    catalog.patchAccount('alice', { writesPaused: true })
    const aliceEntry = await vaultJournals.createTextEntry(a1.session, { title: 'Alice', content: 'alice private text' })
    await a1.session.engine.drain()
    expect(await a1.session.pending.count()).toBe(1)
    a1.session.dispose()
    expect(a1.session.decoded.size).toBe(0)

    // Bob signs in on the same browser profile.
    const b1 = bob.device('laptop', DB)
    await b1.session.start()
    expect(await b1.session.pending.count()).toBe(0)
    expect(await vaultJournals.getEntry(b1.session, aliceEntry)).toBeNull()
    const bobEntry = await vaultJournals.createTextEntry(b1.session, { title: 'Bob', content: 'bob private text' })
    await b1.session.engine.drain()
    expect(b1.session.engine.status).toMatchObject({ phase: 'idle', pending: 0 })
    const bobList = await nextValue<JournalEntry[]>(
      (onData, onError) => vaultJournals.streamEntries(b1.session, 'bob', onData, onError),
      (entries) => entries.length > 0,
    )
    expect(bobList.map((e) => e.id)).toEqual([bobEntry])
    // Bob's commit carried only his own item, and nothing reached Alice's storage.
    expect(catalog.user('bob').commits.flatMap((c) => c.delta.map((d) => d.itemId))).toEqual([bobEntry])
    expect(catalog.user('alice').commits).toEqual([])
    expect((await readVault(alice.storage, alice.dek)).revision).toBe(0)
    expect(catalog.calls.filter((c) => c.uid === 'alice' && c.deviceId === 'device-laptop' && c.route === 'commit')).toEqual([])
    b1.session.dispose()

    // Alice signs back in: her change is still there and goes through.
    expect(await new PendingOperationStore('alice', DB).count()).toBe(1)
    catalog.patchAccount('alice', { writesPaused: false })
    const a2 = alice.device('laptop', DB)
    await a2.session.start()
    expect(a2.session.engine.status).toMatchObject({ phase: 'idle', pending: 0 })
    expect((await vaultJournals.getEntry(a2.session, aliceEntry))?.content).toBe('alice private text')
    expect(await vaultJournals.getEntry(a2.session, bobEntry)).toBeNull()
    const head = await readVault(alice.storage, alice.dek)
    expect([...head.state.latest.keys()]).toEqual([aliceEntry])
  })

  it('a session whose pending rows belong to another vault refuses to send them', async () => {
    const world = await createWorld()
    const a = world.device('a')
    await a.session.pending.add({
      createdAtMs: 1,
      vaultId: 'some-other-vault',
      storageGeneration: 1,
      mutations: [{ kind: 'delete', id: 'x', itemType: 'entry', deletedAtMs: 1 }],
    })
    await a.session.engine.drain()
    expect(a.store.puts).toEqual([])
    expect(await a.session.pending.count()).toBe(1)
    expect(a.session.engine.status.phase).toBe('blocked')
  })
})
