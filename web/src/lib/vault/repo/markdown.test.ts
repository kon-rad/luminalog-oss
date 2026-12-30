import 'fake-indexeddb/auto'
import { execFileSync } from 'node:child_process'
import { mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { expect, it, vi } from 'vitest'
import { toBase64, type MarkdownDocument } from '@argo/vault'
import { parseAccount, type VaultAccount } from '../sync/catalogClient'
import { MarkdownEntries } from './markdownEntries'
import { MarkdownRepository } from './markdown'

import { projectMarkdown, emptyState, messagesBatchId, seal, type ConversationRecord, type MessagesRecord } from '@argo/vault'
import { buildConversationRecord, buildMessage } from './recordCodec'
import { MarkdownChats } from './markdownChats'

const vaultId = 'd16dbe9b-33f7-49a1-b8ad-e7e6e320f2e5'
const account = parseAccount({ backend: 'vault', storageKind: 'argo_s3', documentFormat: 'argo-md/1',
  vaultId, storageGeneration: 3, headRevision: 0 }) as VaultAccount

async function fixture(stageEntry = true) {
  const raw = crypto.getRandomValues(new Uint8Array(32))
  const key = await crypto.subtle.importKey('raw', raw, 'AES-GCM', false, ['encrypt', 'decrypt'])
  const uid = crypto.randomUUID()
  const store: Record<string, { bytes: string; etag: string }> = {}
  let loseReply = false
  const make = (generation = 3, client: string = uid) => new MarkdownRepository(client, { ...account, storageGeneration: generation }, () => key, async body => {
    expect(body).toMatchObject({ format: 'argo-md/1', storageGeneration: 3, vaultId })
    const r = body as Record<string, string>
    const old = store[r.key]
    if (r.op === 'list') return { keys: Object.keys(store).filter(k => k.includes('/documents/')) }
    if (r.op === 'get') return old
    if (old && old.bytes === r.bytes) return { etag: old.etag }
    if (old ? old.etag !== r.ifMatch : r.ifNoneMatch !== '*') throw Object.assign(new Error('conflict'), { status: 409, code: 'markdown_conflict' })
    const etag = '"' + crypto.randomUUID() + '"'
    store[r.key] = { bytes: r.bytes, etag }
    if (loseReply && r.key.includes('/documents/')) { loseReply = false; throw new Error('timeout') }
    return { etag }
  })
  const repo = make()
  const files = await Promise.all(['image/png', 'video/mp4', 'audio/mpeg', 'application/octet-stream'].map(
    (mime, i) => repo.attachment('file' + i, mime, new Uint8Array([i, 0, 255]))))
  const body = '  東京 e\u0301\r\n[chat](../conversations/missing.md)\n![photo](../assets/' + files[0].asset.digest + ')\n\n'
  const doc: MarkdownDocument = { kind: 'entry', id: 'web', body, title: 'private synthetic title',
    createdAtMs: 1, updatedAtMs: 2, meta: { custom: { nested: ['β', false] } }, assets: files.map(f => f.asset) }
  const id = stageEntry ? await repo.stage(doc, undefined, files.map(f => f.upload)) : ''
  return { make, store, raw, doc, id, repo, lose: () => { loseReply = true } }
}

it('requires an explicit, unambiguous catalog capability', () => {
  expect(account.documentFormat).toBe('argo-md/1')
  expect(() => parseAccount({ ...account, documentFormat: 'argo-md/2' })).toThrow()
  expect(() => parseAccount({ ...account, fileMode: true })).toThrow()
})

it('replays exact ciphertext, isolates generations, retains conflicts and rejects incomplete scans', async () => {
  const { make, repo, store, lose, id, doc } = await fixture()
  lose()
  await expect(repo.retry(id)).rejects.toThrow('timeout')
  expect(await make(4).pending()).toEqual([])
  expect(await make().pending()).toEqual([id])
  const base = await make().retry(id)
  expect(base.document).toEqual(doc)
  const edit = await repo.stage({ ...doc, title: 'new' }, base)
  const stale = await repo.stage(null, base)
  const next = await repo.retry(edit)
  await expect(repo.retry(stale)).rejects.toMatchObject({ current: { revision: 2 }, draft: { document: null } })
  expect((await make().draft(stale)).document).toBeNull()
  const deleted = await repo.retry(await repo.stage(null, next))
  expect(deleted.document).toBeNull()
  delete store[Object.keys(store).find(k => k.includes('/documents/'))!]
  await expect(repo.refresh()).rejects.toThrow()
  expect(await make().reopen()).toEqual([deleted])
})

it('blocks corrupt media before publishing a head', async () => {
  const { repo, id, store, doc } = await fixture()
  const base = await repo.retry(id)
  store[Object.keys(store).find(k => k.includes('/assets/'))!].bytes = 'AA=='
  const edit = await repo.stage(doc, base)
  await expect(repo.retry(edit)).rejects.toThrow()
  expect(await repo.pending()).toEqual([edit])
  expect(await repo.reopen()).toEqual([base])
})

it.runIf(process.platform === 'darwin')('exchanges real Swift and browser repositories in both directions', async () => {
  const { repo, store, raw, doc, id, make } = await fixture()
  await repo.retry(id)
  const dir = mkdtempSync(tmpdir() + '/argo-peer-')
  try {
    compilePeer(dir)
    const input = JSON.stringify({ key: toBase64(raw), vault: vaultId, store, body: doc.body })
    Object.assign(store, JSON.parse(execFileSync(dir+'/peer', [], { input, encoding: 'utf8' })))
    const heads = await make().refresh()
    expect(heads.find(h => h.id === 'web')?.document).toEqual({ ...doc, updatedAtMs: 3, body: doc.body + 'Swift 📝\n' })
    const swift = heads.find(h => h.id === 'swift')!
    expect((await new MarkdownEntries('fixture', repo).list()).find(e => e.id === 'swift')?.content)
      .toBe('[web](../entries/web.md)\r\nnative')
    expect(await repo.download(swift.document!.assets[1])).toEqual(new Uint8Array([9, 8, 7]))
    expect(swift.document).toMatchObject({ meta: { custom: [1, 'two'] } })
    expect(await repo.download(swift.document!.assets[0])).toEqual(new Uint8Array([0, 255, 12]))
    expect(await make().reopen()).toEqual(heads)
  } finally { rmSync(dir, { recursive: true, force: true }) }
}, 60000)

it('edits through the journal model without rewriting the export suffix or unknown fields', async () => {
  const { repo, id, doc } = await fixture()
  const base = await repo.retry(id)
  const suffix = '\n\n## Linked entries\n\n[other](../entries/other.md)'
  await repo.retry(await repo.stage({ ...doc, body: doc.body + suffix,
    meta: { ...doc.meta, generatedSuffix: suffix, related: ['other'] } }, base))
  const model = new MarkdownEntries('fixture', repo)
  expect((await model.list())[0].content).toEqual(doc.body)
  await model.edit('web', { content: 'changed\r\n', fields: ['content'] })
  const [saved] = await repo.reopen()
  expect(saved.document).toMatchObject({ body: 'changed\r\n' + suffix, assets: doc.assets,
    meta: { ...doc.meta, generatedSuffix: suffix, related: ['other'] } })
  const created = await model.create({ title: 'New', content: '  new\n', promptText: 'prompt' })
  expect((await model.list()).find(e => e.id === created)).toMatchObject({ content: '  new\n', promptText: 'prompt' })
  await model.edit(created, null)
  expect((await model.list()).map(e => e.id)).toEqual(['web'])
})

it('rebuilds inbound links and drops deleted targets while preserving downloadable files', async () => {
  const { repo, id } = await fixture()
  await repo.retry(id)
  const model = new MarkdownEntries('fixture', repo)
  const b = await model.create({ title: 'B', content: '' })
  const c = await model.create({ title: 'C', content: '' })
  await model.connect('web', [b, c, b], [new File([new Uint8Array([1, 255])], 'notes.pdf', { type: 'application/pdf' })])
  expect((await model.connections(b)).options.find(o => o.id === 'web')?.linked).toBe(true)
  await model.edit(c, null)
  const { options, files } = await model.connections('web')
  expect(options).toEqual([{ id: b, title: 'B', linked: true }])
  expect(await model.download('web', files[4].ref)).toEqual(new Uint8Array([1, 255]))
  expect((await model.list()).find(e => e.id === b)?.content).toBe('')
})

it('keeps both revisions until explicit resolution against the current head', async () => {
  const { repo, make, doc, id } = await fixture()
  const base = await repo.retry(id)
  const first = await repo.stage({ ...doc, title: 'remote' }, base)
  const second = await repo.stage({ ...doc, title: 'local' }, base)
  await repo.retry(first)
  const [conflict] = await make().resume()
  expect(conflict.operation).toBe(second)
  expect(conflict.current?.document?.title).toBe('remote')
  expect(conflict.draft.document?.title).toBe('local')
  const saved = await make().resolve(conflict, { ...doc, title: 'reviewed' })
  expect(saved.revision).toBe(3)
  expect(await repo.pending()).toEqual([])
})

it('preserves every batch, persona and recording through Swift append, browser append and Swift reopen', async () => {
  const { repo, store, raw, make } = await fixture(false)
  const state = emptyState()
  const key = repo.key()
  const id = 'companion-long'
  const audio = await repo.attachment('voice.m4a', 'audio/mp4', new Uint8Array([91,0,255]))
  const photo = await repo.attachment('photo.jpg', 'image/jpeg', new Uint8Array([17,1]))
  const media = new Map([['audio', audio.asset], ['photo', photo.asset]])
  const parent = { ...await buildConversationRecord({ id, kind: 'voice', personaId: 'sage', title: '長', nowMs: 1 }, key),
    rev: 1, batchCount: 3, sessions: [{ sessionId: 's', mode: 'voice', startedAtMs: 1,
      recording: { ref: 'audio', cipher: 'LLM1', durationSec: 3, sha256: null, bytes: null } }] } as ConversationRecord
  state.latest.set(id, parent)
  const expected = Array.from({ length: 137 }, (_, i) => ({ id: 'm'+i, atMs: 1000-i,
    text: i === 0 ? '' : 'é e\u0301 🐦 '+i+'\r\n<!--argo-message:fake\n\\<!--argo-message:\n\n', author: i%2 ? 'user' : 'assistant' } as const))
  for (let batch = 0; batch < 3; batch++) {
    const bid = messagesBatchId(id, batch)
    const messages = await Promise.all(expected.slice(batch*50,batch*50+50).map(async m => ({
      ...await buildMessage(m.id, m.author, m.text, m.atMs, key), extension: '-->β',
      modelUsage: await seal(key, '{"textModelID":"abc"}', 'messages.modelUsage'),
    })))
    state.latest.set(bid, { id: bid, t: 'messages', rev: 2, batch, conversationId: id, messages, custom: batch } as MessagesRecord)
  }
  const last = state.latest.get(messagesBatchId(id, 2)) as MessagesRecord
  last.messages[0].attachments = [{ ref: 'photo' } as typeof last.messages[0]['attachments'][number]]
  state.latest.delete(last.id)
  await expect(projectMarkdown(key, state, id, media)).rejects.toThrow()
  state.latest.set(last.id, last)
  await expect(projectMarkdown(key, state, id, new Map())).rejects.toThrow()
  const doc = await projectMarkdown(key, state, id, media)
  if (doc.kind !== 'conversation') throw Error()
  expect(doc.messages.map(({meta, ...m}) => m)).toEqual(expected)
  expect(doc.messages[101].meta?.extension).toBe('-->β')
  await repo.retry(await repo.stage(doc, undefined, [audio.upload, photo.upload]))
  const chats = new MarkdownChats('fixture', make())
  expect((await chats.get(id))?.personaId).toBe('sage')
  if (process.platform !== 'darwin') return
  const dir = mkdtempSync(tmpdir()+'/argo-thread-')
  try {
    compilePeer(dir)
    const exchange = (expectedDoc: typeof doc, append: boolean) => {
      const input = JSON.stringify({ key: toBase64(raw), vault: vaultId, store, expectedDoc, append })
      Object.assign(store, JSON.parse(execFileSync(dir+'/peer', [], { input, encoding: 'utf8' })))
    }
    exchange(doc, true)
    const updated = (await make().refresh()).find(h => h.id === id)!.document!
    if (updated.kind !== 'conversation') throw Error()
    expect(updated.messages.slice(0,137)).toEqual(doc.messages)
    expect(updated.messages[137]).toMatchObject({ id: 'swift', author: 'user', text: 'Swift\r\n<!--argo-message:\n', atMs: 5000 })
    expect(updated.assets).toEqual(doc.assets)
    expect(updated.meta).toEqual(doc.meta)
    await chats.append(id, { id: 'web', author: 'assistant', atMs: 6000, text: 'web' })
    const final = (await make().reopen()).find(h => h.id === id)!.document!
    if (final.kind !== 'conversation') throw Error()
    expect(final.messages).toEqual([...updated.messages, { id: 'web', author: 'assistant', atMs: 6000, text: 'web' }])
    const voice = (await make().reopen()).find(h => h.id !== id)!.document!
    if (voice.kind !== 'conversation') throw Error()
    expect(voice.meta?.source).toMatchObject({ personaId: 'p2', companionSharing: false })
    expect(voice.messages.map(({ id, author, atMs, text, meta }) => [id, author, atMs, text, meta?.voiceSequence]))
      .toEqual(Array.from({length: 113}, (_, i) => ['t'+i, i%2 ? 'assistant' : 'user', (200-i)*1000, 'voice '+i+'\n\\<!--argo-message:📝', i]))
    expect(await repo.download(voice.assets[0])).toEqual(new Uint8Array([3,9,255]))
    await chats.append(voice.id, { id: 'web-voice', author: 'assistant', atMs: 7000, text: 'reply' })
    exchange(final, false)
    expect((await make().refresh()).find(h => h.id === voice.id)?.document).toBeNull()
    expect(Object.keys(store).filter(k => k.includes('/documents/'))).toHaveLength(2)
  } finally { rmSync(dir, { recursive: true, force: true }) }
}, 120000)

function compilePeer(dir: string) {
    const core = '../ios/LuminaLog/Core/'
    execFileSync('swiftc', [
      ...['VaultJSON','VaultEnvelope','VaultError','VaultFormat','VaultRecord','VaultState','VaultRecordViews'].map(f => core+'Vault/Format/'+f+'.swift'),
      ...['FieldCipher','EncryptedField','WrappedKey','MediaCipher','RecoveryCode'].map(f => core+'Crypto/'+f+'.swift'),
      ...['AIGeneration','Chat','ChatMessage','CognitiveMap','EmotionScore','JournalEntry','WordCount'].map(f => core+'Models/'+f+'.swift'),
      ...['MarkdownChats','MarkdownRepository','MarkdownJournalRepository','VaultRecordMapping'].map(f => core+'Vault/Repositories/'+f+'.swift'),
      core+'Persistence/ChatRepository.swift', core+'Persistence/JournalRepository.swift', '../ios/scripts/markdown/Peer.swift', '-o', dir+'/peer',
    ])
}

it('rebases independent appends, recovers exact ciphertext and refuses stale resurrection', async () => {
  const { repo, make, lose } = await fixture(false)
  const phone = make(3, crypto.randomUUID())
  const a = new MarkdownChats('fixture', repo), b = new MarkdownChats('fixture', phone)
  const id = await a.create({ personaId: 'sage' })
  await b.get(id)
  const first = { id: 'first', atMs: 77, text: 'one', author: 'user' }
  await a.append(id, first)
  await b.append(id, { ...first, id: 'second', text: 'two', atMs: 1 })
  expect((await a.messages(id)).map(m => m.id)).toEqual(['first','second'])
  await a.append(id, { ...first, atMs: 100 })
  await expect(a.append(id, { ...first, text: 'changed' })).rejects.toThrow()
  lose()
  await expect(a.append(id, { ...first, id: 'third' })).rejects.toThrow('timeout')
  expect(await make().pending()).toHaveLength(1)
  expect((await new MarkdownChats('fixture', make()).messages(id)).map(m => m.id)).toEqual(['first','second','third'])
  expect(await make().pending()).toHaveLength(0)
  await a.change(id, null)
  await expect(b.append(id, { ...first, id: 'late' })).rejects.toMatchObject({ current: { document: null } })
  expect(await phone.pending()).toHaveLength(1)
  expect(await a.get(id)).toBeNull()
})

it('transfers large media outside JSON and refreshes unchanged heads without fetching video', async () => {
  const key = await crypto.subtle.generateKey({name:'AES-GCM',length:256},false,['encrypt','decrypt'])
  let blob: Uint8Array | undefined
  let head: {key:string;bytes:string;etag:string} | undefined
  let digest = ''
  let reads = 0
  const post = async (value:unknown) => {
    const body = value as { op:string; key:string; digest:string; bytes:string }
    if (body.op === 'assetRead' || body.op === 'assetWrite') {
      digest = body.digest
      return {url:'https://storage.example.test/'+digest}
    }
    if (body.op === 'put') {
      head = {key:body.key, bytes:body.bytes, etag:'v1'}
      return {etag:'v1'}
    }
    if (body.op === 'list' && head) return {keys:[head.key],available:[digest],etags:{[head.key]:'v1'}}
    if (body.op === 'get' && head && body.key === head.key) { reads++; return head }
    throw new Error('Unexpected request')
  }
  const transfer = vi.fn(async (_url:string, init:RequestInit) => {
    if (init.method === 'PUT') {
      expect(new Headers(init.headers).get('If-None-Match')).toBe('*')
      blob = init.body as Uint8Array
      return new Response(null)
    }
    return new Response(new Uint8Array(blob!))
  })
  vi.stubGlobal('fetch', transfer)
  try {
    const repo = new MarkdownRepository(crypto.randomUUID(),account,()=>key,post)
    const raw = new Uint8Array(8 * 1024 * 1024)
    const pair = await repo.attachment('video.mp4','video/mp4',raw)
    const id = await repo.stage({id:'day',kind:'entry',createdAtMs:1,updatedAtMs:1,title:'',body:'',assets:[pair.asset]},
      undefined,[pair.upload])
    await repo.retry(id)
    expect(blob!.length).toBeGreaterThan(raw.length)
    expect(transfer).toHaveBeenCalledTimes(2)
    await repo.refresh()
    expect(reads).toBe(1)
    expect(transfer).toHaveBeenCalledTimes(2)
    blob![42] ^= 1
    await expect(repo.download(pair.asset)).rejects.toThrow()
  } finally { vi.unstubAllGlobals() }
})
