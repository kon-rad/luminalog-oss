import 'fake-indexeddb/auto'
import { describe, expect, it } from 'vitest'
import {
  MANIFEST_PREFIX,
  POINTER_KEY,
  SEGMENT_PREFIX,
  isTombstone,
  liveRecords,
  readVault,
  type EntryRecord,
  type VaultRecord,
} from '@argo/vault'
import { vaultChats, vaultJournals } from '../repo'
import { closeSyncConnections } from './pendingStore'
import { createWorld, plain, type TestWorld } from './testing/harness'

const isPointer = (key: string) => key === POINTER_KEY
const isSegment = (key: string) => key.startsWith(SEGMENT_PREFIX)

async function vaultHead(world: TestWorld) {
  return readVault(world.storage, world.dek)
}

async function manifestCount(world: TestWorld): Promise<number> {
  return (await world.storage.list(MANIFEST_PREFIX)).length
}

describe('commit steps: interrupt, then resume', () => {
  it('interrupted during the object upload: nothing is committed, resume writes one revision', async () => {
    const world = await createWorld()
    const a = world.device('a')
    a.store.fault = { match: isSegment, when: 'before' }
    const id = await vaultJournals.createTextEntry(a.session, { title: 'T', content: 'first words' })
    const status = await a.session.engine.drain()
    expect(status.phase).toBe('offline')
    expect(status.pending).toBe(1)
    expect((await vaultHead(world)).revision).toBe(0)
    expect((await a.session.pending.list())[0]!.state).toBe('staged')

    await a.session.engine.drain()
    expect(a.session.engine.status).toMatchObject({ phase: 'idle', pending: 0 })
    const head = await vaultHead(world)
    expect(head.revision).toBe(1)
    expect(head.state.latest.get(id)?.rev).toBe(1)
    expect(world.catalog.user(world.uid).account.headRevision).toBe(1)
  })

  it('interrupted after the upload, before the pointer write: resume commits the same revision once', async () => {
    const world = await createWorld()
    const a = world.device('a')
    a.store.fault = { match: isPointer, when: 'before' }
    const id = await vaultJournals.createTextEntry(a.session, { title: 'T', content: 'first words' })
    await a.session.engine.drain()
    expect(a.session.engine.status.phase).toBe('offline')
    const stuck = (await a.session.pending.list())[0]!
    expect(stuck.state).toBe('objectsUploaded')
    expect(stuck.attempt?.revision).toBe(1)
    expect((await vaultHead(world)).revision).toBe(0)
    expect(await manifestCount(world)).toBe(1)

    // The tab is closed and opened again.
    a.session.dispose()
    await closeSyncConnections()
    const again = world.device('a')
    await again.session.start()
    expect(again.session.engine.status).toMatchObject({ phase: 'idle', pending: 0 })
    const head = await vaultHead(world)
    expect(head.revision).toBe(1)
    expect(head.manifest?.operationId).toBe(stuck.operationId)
    // The manifest the first try stored is the one the pointer names: no second one.
    expect(await manifestCount(world)).toBe(1)
    expect(world.catalog.user(world.uid).commits).toHaveLength(1)
    expect(world.catalog.user(world.uid).items.get(id)?.revision).toBe(1)
  })

  it('pointer write lands but its response is lost: resume finds it and writes no second revision', async () => {
    const world = await createWorld()
    const a = world.device('a')
    a.store.fault = { match: isPointer, when: 'after' }
    const id = await vaultJournals.createTextEntry(a.session, { title: 'T', content: 'first words' })
    await a.session.engine.drain()
    expect(a.session.engine.status.phase).toBe('offline')
    expect((await a.session.pending.list())[0]!.state).toBe('objectsUploaded')
    expect((await vaultHead(world)).revision).toBe(1)
    expect(world.catalog.user(world.uid).account.headRevision).toBe(0)

    a.session.dispose()
    await closeSyncConnections()
    const again = world.device('a')
    await again.session.start()
    expect(again.session.engine.status).toMatchObject({ phase: 'idle', pending: 0 })
    expect((await vaultHead(world)).revision).toBe(1)
    expect(await manifestCount(world)).toBe(1)
    const user = world.catalog.user(world.uid)
    expect(user.account.headRevision).toBe(1)
    expect(user.commits).toHaveLength(1)
    expect(user.commits[0]!.delta.map((d) => d.itemId)).toEqual([id])
  })

  it('catalog commit lands but its response is lost: the retry is answered as a replay', async () => {
    const world = await createWorld()
    const a = world.device('a')
    world.catalog.commitFault = 'after'
    await vaultJournals.createTextEntry(a.session, { title: 'T', content: 'first words' })
    await a.session.engine.drain()
    expect(a.session.engine.status.phase).toBe('offline')
    expect((await a.session.pending.list())[0]!.state).toBe('pointerCommitted')
    expect(world.catalog.user(world.uid).account.headRevision).toBe(1)

    a.session.dispose()
    await closeSyncConnections()
    const again = world.device('a')
    await again.session.start()
    expect(again.session.engine.status).toMatchObject({ phase: 'idle', pending: 0 })
    expect((await vaultHead(world)).revision).toBe(1)
    expect(world.catalog.user(world.uid).commits).toHaveLength(1)
    expect(await again.session.pending.count()).toBe(0)
  })

  it('catalog commit never arrives: the same request is sent again', async () => {
    const world = await createWorld()
    const a = world.device('a')
    world.catalog.commitFault = 'before'
    await vaultJournals.createTextEntry(a.session, { title: 'T', content: 'first words' })
    await a.session.engine.drain()
    expect(a.session.engine.status.phase).toBe('offline')
    await a.session.engine.drain()
    expect(a.session.engine.status.phase).toBe('idle')
    expect(world.catalog.user(world.uid).commits).toHaveLength(1)
    expect((await vaultHead(world)).revision).toBe(1)
  })

  it('retrying twice, at every step, still produces one revision', async () => {
    const world = await createWorld()
    const a = world.device('a')
    a.store.fault = { match: isPointer, when: 'before' }
    await vaultJournals.createTextEntry(a.session, { title: 'T', content: 'first words' })
    await a.session.engine.drain()
    a.store.fault = { match: isPointer, when: 'after' }
    await a.session.engine.drain()
    world.catalog.commitFault = 'after'
    await a.session.engine.drain()
    world.catalog.commitFault = 'before'
    await a.session.engine.drain()
    await a.session.engine.drain()
    await a.session.engine.drain()
    expect(a.session.engine.status).toMatchObject({ phase: 'idle', pending: 0 })
    const head = await vaultHead(world)
    expect(head.revision).toBe(1)
    expect(liveRecords(head.state).filter((r) => r.t === 'entry')).toHaveLength(1)
    expect(await manifestCount(world)).toBe(1)
    expect(world.catalog.user(world.uid).commits).toHaveLength(1)
  })
})

describe('two devices', () => {
  async function seeded() {
    const world = await createWorld()
    const a = world.device('a')
    const one = await vaultJournals.createTextEntry(a.session, { title: 'One', content: 'entry one' })
    const two = await vaultJournals.createTextEntry(a.session, { title: 'Two', content: 'entry two' })
    await a.session.engine.drain()
    const b = world.device('b')
    await b.session.start()
    return { world, a, b, one, two }
  }

  it('edits to different items both land', async () => {
    const { world, a, b, one, two } = await seeded()
    // Both devices read the same head, then edit different entries.
    await a.session.engine.head()
    await b.session.engine.head()
    await vaultJournals.applyEntryEdit(a.session, one, 'One', 'edited on a', ['content'], new Date())
    await vaultJournals.applyEntryEdit(b.session, two, 'Two', 'edited on b', ['content'], new Date())
    await a.session.engine.drain()
    await b.session.engine.drain()
    expect(b.session.engine.status).toMatchObject({ phase: 'idle', pending: 0 })
    expect(b.session.engine.status.notes).toEqual([])

    const head = await vaultHead(world)
    expect((await plain(world.dek, head.state.latest.get(one))).content).toBe('edited on a')
    expect((await plain(world.dek, head.state.latest.get(two))).content).toBe('edited on b')
    expect(liveRecords(head.state).filter((r) => r.t === 'entry')).toHaveLength(2)
    expect(world.catalog.user(world.uid).account.headRevision).toBe(head.revision)
  })

  it('edits to the same item keep both versions: the second becomes a conflict sibling', async () => {
    const { world, a, b, one } = await seeded()
    await a.session.engine.head()
    await b.session.engine.head()
    await vaultJournals.applyEntryEdit(a.session, one, 'One', 'version from a', ['content'], new Date())
    await vaultJournals.applyEntryEdit(b.session, one, 'One', 'version from b', ['content'], new Date())
    await a.session.engine.drain()
    await b.session.engine.drain()
    expect(b.session.engine.status).toMatchObject({ phase: 'idle', pending: 0 })

    const head = await vaultHead(world)
    expect((await plain(world.dek, head.state.latest.get(one))).content).toBe('version from a')
    const sibling = liveRecords(head.state).find(
      (r) => r.t === 'entry' && (r as EntryRecord).links.some((l) => l.rel === 'conflictOf' && l.id === one),
    ) as EntryRecord | undefined
    expect(sibling).toBeDefined()
    expect(sibling!.id).not.toBe(one)
    expect((await plain(world.dek, sibling)).content).toBe('version from b')
    expect(b.session.engine.status.notes).toEqual([
      { kind: 'sibling', itemId: one, itemType: 'entry', newItemId: sibling!.id, reason: 'both-edited' },
    ])
    // The catalog lists both.
    const items = world.catalog.user(world.uid).items
    expect(items.get(one)?.deleted).toBe(false)
    expect(items.get(sibling!.id)?.deleted).toBe(false)
  })

  it('a delete on one device and an edit on another never undeletes', async () => {
    const { world, a, b, one } = await seeded()
    await a.session.engine.head()
    await b.session.engine.head()
    await vaultJournals.deleteEntry(a.session, one)
    await vaultJournals.applyEntryEdit(b.session, one, 'One', 'edited after the delete', ['content'], new Date())
    await a.session.engine.drain()
    await b.session.engine.drain()
    expect(b.session.engine.status).toMatchObject({ phase: 'idle', pending: 0 })

    const head = await vaultHead(world)
    expect(isTombstone(head.state.latest.get(one) as VaultRecord)).toBe(true)
    expect(head.state.ignored).toEqual([])
    const recovered = liveRecords(head.state).find(
      (r) => r.t === 'entry' && (r as EntryRecord).links.some((l) => l.rel === 'recoveredFrom' && l.id === one),
    ) as EntryRecord | undefined
    expect(recovered).toBeDefined()
    expect((await plain(world.dek, recovered)).content).toBe('edited after the delete')
    expect(world.catalog.user(world.uid).items.get(one)?.deleted).toBe(true)
    expect(await vaultJournals.getEntry(b.session, one)).toBeNull()
  })

  it('an edit that lands first is still deleted by the later delete', async () => {
    const { world, a, b, one } = await seeded()
    await a.session.engine.head()
    await b.session.engine.head()
    await vaultJournals.applyEntryEdit(b.session, one, 'One', 'edited first', ['content'], new Date())
    await vaultJournals.deleteEntry(a.session, one)
    await b.session.engine.drain()
    await a.session.engine.drain()
    const head = await vaultHead(world)
    expect(isTombstone(head.state.latest.get(one) as VaultRecord)).toBe(true)
    expect(liveRecords(head.state).filter((r) => r.t === 'entry')).toHaveLength(1)
  })

  it('a background update of a deleted entry is dropped, not turned into a copy', async () => {
    const { world, a, b, one } = await seeded()
    await a.session.engine.head()
    await b.session.engine.head()
    await vaultJournals.deleteEntry(a.session, one)
    await vaultJournals.setExcludeFromShare(b.session, one, true)
    await a.session.engine.drain()
    await b.session.engine.drain()
    const head = await vaultHead(world)
    expect(isTombstone(head.state.latest.get(one) as VaultRecord)).toBe(true)
    expect(liveRecords(head.state).filter((r) => r.t === 'entry')).toHaveLength(1)
    expect(b.session.engine.status).toMatchObject({ phase: 'idle', pending: 0 })
  })

  it('messages sent to one conversation from two devices merge by ID, in time order', async () => {
    const { world, a, b } = await seeded()
    const chatId = await vaultChats.createChat(a.session, { title: 'Talk' })
    await a.session.engine.drain()
    await b.session.reader.sync()
    const chatA = (await vaultChats.getChat(a.session, chatId))!
    const chatB = (await vaultChats.getChat(b.session, chatId))!
    await a.session.engine.head(true)
    await b.session.engine.head(true)
    await vaultChats.saveMessage(a.session, chatA, world.dek, 'm-a', 'user', 'from a')
    await vaultChats.saveMessage(b.session, chatB, world.dek, 'm-b', 'user', 'from b')
    await a.session.engine.drain()
    await b.session.engine.drain()
    expect(b.session.engine.status).toMatchObject({ phase: 'idle', pending: 0 })
    await a.session.reader.sync()
    const seenByA = await vaultChats.listMessages(a.session, chatId)
    const seenByB = await vaultChats.listMessages(b.session, chatId)
    expect(seenByA.map((m) => m.text)).toEqual(['from a', 'from b'])
    expect(seenByB.map((m) => m.text)).toEqual(['from a', 'from b'])
    const head = await vaultHead(world)
    expect(liveRecords(head.state).filter((r) => r.t === 'conversation')).toHaveLength(1)
  })

  it('a revision whose catalog commit was lost is replayed by another device', async () => {
    const { world, a, b, one } = await seeded()
    // Device a commits the pointer, then disappears before telling the catalog.
    world.catalog.commitFault = 'before'
    await vaultJournals.applyEntryEdit(a.session, one, 'One', 'only in the vault', ['content'], new Date())
    await a.session.engine.drain()
    a.session.dispose()
    const vaultRevision = (await vaultHead(world)).revision
    expect(world.catalog.user(world.uid).account.headRevision).toBe(vaultRevision - 1)

    await b.session.engine.reconcile()
    const user = world.catalog.user(world.uid)
    expect(user.account.headRevision).toBe(vaultRevision)
    expect(user.items.get(one)?.revision).toBe(vaultRevision)
    await b.session.reader.sync()
    expect((await vaultJournals.getEntry(b.session, one))?.content).toBe('only in the vault')
  })

  it('replays several missing revisions in order, then commits its own change on top', async () => {
    const { world, a, b, one, two } = await seeded()
    // Both entries are on screen (cached) before the connection drops.
    await vaultJournals.getEntries(a.session, [one, two])
    world.catalog.offline = true
    await vaultJournals.applyEntryEdit(a.session, one, 'One', 'offline edit 1', ['content'], new Date())
    await a.session.engine.drain()
    // Catalog unreachable: nothing was written, the change waits.
    expect(a.session.engine.status.phase).toBe('offline')
    world.catalog.offline = false
    world.catalog.commitFault = 'before'
    await a.session.engine.drain()
    world.catalog.commitFault = 'before'
    await vaultJournals.applyEntryEdit(a.session, two, 'Two', 'offline edit 2', ['content'], new Date())
    await a.session.engine.drain()
    a.session.dispose()
    const before = world.catalog.user(world.uid).account.headRevision
    const vaultRevision = (await vaultHead(world)).revision
    expect(vaultRevision).toBeGreaterThan(before)

    await vaultJournals.createTextEntry(b.session, { title: 'Three', content: 'from b' })
    await b.session.engine.drain()
    expect(b.session.engine.status).toMatchObject({ phase: 'idle', pending: 0 })
    const user = world.catalog.user(world.uid)
    const head = await vaultHead(world)
    expect(user.account.headRevision).toBe(head.revision)
    expect(user.commits.map((c) => c.revision)).toEqual(user.commits.map((_, i) => i + 1))
    expect(user.account.headManifestSha256).toBe(head.pointer?.manifestSha256)
  })
})

describe('refusals stop writing and keep the change', () => {
  it('writes_paused: the change stays staged and goes through once writes resume', async () => {
    const world = await createWorld()
    const a = world.device('a')
    await a.session.start()
    world.catalog.patchAccount(world.uid, { writesPaused: true })
    const id = await vaultJournals.createTextEntry(a.session, { title: 'T', content: 'kept' })
    await a.session.engine.drain()
    expect(a.session.engine.status).toMatchObject({ phase: 'blocked', block: 'writes_paused', pending: 1 })
    // Still readable from the device while it waits.
    expect((await vaultJournals.getEntry(a.session, id))?.content).toBe('kept')
    world.catalog.patchAccount(world.uid, { writesPaused: false })
    await a.session.engine.drain()
    expect(a.session.engine.status).toMatchObject({ phase: 'idle', block: null, pending: 0 })
  })

  it('stale_generation: stops before any write and stays stopped until the account is reloaded', async () => {
    const world = await createWorld()
    const a = world.device('a')
    world.catalog.patchAccount(world.uid, { storageGeneration: 2 })
    await vaultJournals.createTextEntry(a.session, { title: 'T', content: 'kept' })
    await a.session.engine.drain()
    expect(a.session.engine.status).toMatchObject({
      phase: 'blocked',
      block: 'stale_generation',
      pending: 1,
      detail: { storageGeneration: 2 },
    })
    expect(a.store.puts).toEqual([])
    await a.session.engine.drain()
    expect(a.session.engine.status.block).toBe('stale_generation')
    expect(a.store.puts).toEqual([])
    expect(await a.session.pending.count()).toBe(1)
  })

  it('client_update_required: stops, keeps the change, reports the required version', async () => {
    const world = await createWorld()
    const a = world.device('a')
    world.catalog.patchAccount(world.uid, { minFormatVersion: 2 })
    await vaultJournals.createTextEntry(a.session, { title: 'T', content: 'kept' })
    await a.session.engine.drain()
    expect(a.session.engine.status).toMatchObject({
      phase: 'blocked',
      block: 'client_update_required',
      pending: 1,
      detail: { minFormatVersion: 2 },
    })
    expect(a.store.puts).toEqual([])
    expect((await vaultHead(world)).revision).toBe(0)
  })

  it('a refusal at the catalog commit step keeps the committed pointer and the row', async () => {
    const world = await createWorld()
    const a = world.device('a')
    await a.session.start()
    // The pause arrives between the pointer write and the catalog commit.
    await vaultJournals.createTextEntry(a.session, { title: 'T', content: 'kept' })
    world.catalog.commitFault = 'before'
    await a.session.engine.drain()
    expect((await vaultHead(world)).revision).toBe(1)
    world.catalog.patchAccount(world.uid, { writesPaused: true })
    await a.session.engine.drain()
    expect(a.session.engine.status).toMatchObject({ phase: 'blocked', block: 'writes_paused', pending: 1 })
    expect((await a.session.pending.list())[0]!.state).toBe('pointerCommitted')
    world.catalog.patchAccount(world.uid, { writesPaused: false })
    await a.session.engine.drain()
    expect(a.session.engine.status).toMatchObject({ phase: 'idle', pending: 0 })
    expect(world.catalog.user(world.uid).commits).toHaveLength(1)
  })

  it('a pointer older than one already seen is reported, not followed', async () => {
    const world = await createWorld()
    const a = world.device('a')
    await vaultJournals.createTextEntry(a.session, { title: 'T', content: 'one' })
    await a.session.engine.drain()
    const old = (await world.storage.get(POINTER_KEY))!
    await vaultJournals.createTextEntry(a.session, { title: 'T', content: 'two' })
    await a.session.engine.drain()
    const now = (await world.storage.get(POINTER_KEY))!
    await world.storage.put(POINTER_KEY, old.bytes, { ifMatch: now.etag })

    a.session.dispose()
    await closeSyncConnections()
    const again = world.device('a')
    await vaultJournals.createTextEntry(again.session, { title: 'T', content: 'three' })
    await again.session.engine.drain()
    expect(again.session.engine.status).toMatchObject({ phase: 'blocked', block: 'rollback_detected', pending: 1 })
  })
})

it('creates and edits the same encrypted file without reading the vault head', async () => {
  const world = await createWorld()
  const account = world.catalog.user(world.uid).account
  Object.assign(account, { fileMode: true, minFormatVersion: 2, headRevision: 520 })
  const { session } = world.device('files')
  const calls: any[] = []
  let ref: any
  const { sha256Hex, utf8 } = await import('@argo/vault')
  session.catalog.saveFiles = async (body: any) => {
    calls.push(body)
    const { base, row, envelope } = body.files[0]
    expect(base).toBe(calls.length - 1)
    const bytes = utf8(JSON.stringify(envelope))
    const segmentKey = 'vault/items/' + await sha256Hex(utf8(row.itemId)) + '/' + (base+1) + '/' + await sha256Hex(bytes)
    ref = { ...row, revision: base+1, segmentKey }
    await world.storage.put(segmentKey, bytes)
  }
  session.catalog.items = async ids => ref && ids.includes(ref.itemId) ? [ref] : []
  await session.engine.start()
  const id = await vaultJournals.createTextEntry(session, { title: 'Private', content: 'Original' })
  expect((await session.engine.drain()).pending).toBe(0)
  await vaultJournals.updateContent(session, id, 'Offline change')
  await vaultJournals.updateContent(session, id, 'Updated private text')
  expect((await session.engine.drain()).pending).toBe(0)
  expect(calls.map(c => c.files[0].row.itemId)).toEqual([id,id,id])
  expect(JSON.stringify(calls)).not.toContain('Updated private text')
  expect((await plain(world.dek, await session.reader.get(id))).content).toBe('Updated private text')
  const { CatalogError } = await import('./catalogClient')
  const accepted: string[] = []
  session.catalog.saveFiles = async (body: any) => {
    const itemId = body.files[0].row.itemId
    if (itemId === id) throw new CatalogError(409, 'item_conflict')
    accepted.push(itemId)
  }
  await vaultJournals.updateContent(session, id, 'Keep this draft')
  const independent = await vaultJournals.createTextEntry(session, { title: 'Next', content: 'Another entry' })
  expect((await session.engine.drain()).pending).toBe(1)
  expect(accepted).toEqual([independent])
  expect((await plain(world.dek, await session.reader.get(id))).content).toBe('Keep this draft')
  expect(await manifestCount(world)).toBe(0)
})
