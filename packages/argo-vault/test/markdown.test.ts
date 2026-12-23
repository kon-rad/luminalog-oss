import { resolveMarkdownLink, decryptLLM1, mediaRefs, messagesBatchId, projectMarkdown, readVault, type AssetRef } from '../src/index.ts'
import { testDek, loadFixture } from './helpers.ts'

import { describe, expect, it } from 'vitest'
import {
  MarkdownVault, MemoryObjectStore, decodeMarkdown, encodeMarkdown, importDek,
  markdownLink, markdownPath, PreconditionFailedError, IntegrityError, utf8, fromUtf8,
  type MarkdownDocument,
} from '../src/index.ts'

const common = { title: 'A private title', createdAtMs: 1, updatedAtMs: 1, assets: [] }
const entry: MarkdownDocument = { ...common, kind: 'entry', id: 'note-A', body: '# 📖\r\n---\n' }
const chat: MarkdownDocument = { ...common, kind: 'conversation', id: 'chat-B',
  messages: Array.from({ length: 51 }, (_, i) => ({
    id: 'm-' + i, author: i % 2 ? 'assistant' : 'user', atMs: i,
    text: i ? '日記\n\n<!--argo-message:fake-->\n\\<!--argo-message:escaped-->\n' : '',
    meta: { custom: 'a-->b', score: -0.5, tiny: 1e-9 },
  })),
}
async function clients() {
  const store = new MemoryObjectStore()
  const key = await importDek(crypto.getRandomValues(new Uint8Array(32)))
  return { store, key, a: new MarkdownVault(store, key, 'vault'), b: new MarkdownVault(store, key, 'vault') }
}

describe('Markdown vault v1', () => {
  it('round trips text, metadata and 51 messages without splitting files', async () => {
    const { a, b, store } = await clients()
    for (const d of [entry, chat, { ...chat, messages: [] }]) {
      expect(decodeMarkdown(encodeMarkdown(d))).toEqual(d)
    }
    await a.save(entry)
    await b.save(chat)
    const all = await a.sync()
    expect(all.map(v => v.document)).toEqual(expect.arrayContaining([entry, chat]))
    const paths = await store.list('')
    expect(paths).toHaveLength(2)
    for (const path of paths) {
      expect(path).not.toContain(entry.id)
      expect(fromUtf8((await store.get(path))!.bytes)).not.toContain(entry.title)
    }
    const prior = (await b.get(chat))!
    await b.save({ ...chat, messages: chat.messages.slice(1) }, prior)
    expect((await a.sync(all)).find(v => v.id === chat.id)?.revision).toBe(2)
    expect(await store.list('')).toEqual(paths)
  })

  it('links across types and verifies arbitrary binary attachments before publishing', async () => {
    const { a, b, store } = await clients()
    const data = new Uint8Array([0, 1, 254, 255])
    const assets = await Promise.all(['image/png','video/mp4','audio/wav','application/octet-stream']
      .map(mime => a.upload('clip.bin', mime, data)))
    const body = [markdownLink(chat, 'Chat'), ...assets.map(asset => markdownLink(asset, 'Clip'))].join('\n')
    expect(markdownLink(entry, 'A')).toBe('[A](../entries/note-A.md)')
    expect(body).toContain('[Chat](../conversations/chat-B.md)')
    expect(body).toContain('![Clip](../assets/')
    const linked = { ...entry, body, assets }
    expect(resolveMarkdownLink(linked, '../conversations/chat-B.md')).toEqual({ kind: 'conversation', id: 'chat-B' })
    expect(resolveMarkdownLink(linked, '../assets/' + assets[0]!.digest)).toEqual(assets[0])
    expect(resolveMarkdownLink(entry, '../assets/' + assets[0]!.digest)).toBeNull()
    expect(resolveMarkdownLink(linked, '../../entries/a.md')).toBeNull()
    const prior = await a.save(linked)
    for (const asset of assets) expect(await b.download(asset)).toEqual(data)
    await store.put('vault/markdown/v1/assets/' + assets[0]!.digest, data)
    await expect(b.download(assets[0]!)).rejects.toThrow(IntegrityError)
    await expect(a.save({ ...entry, body, assets }, prior)).rejects.toThrow(IntegrityError)
    expect(await b.get(entry)).toEqual(prior)
  })

  it('allows only one concurrent update and preserves a deletion across sync', async () => {
    const { a, b } = await clients()
    const base = await a.save(entry)
    await expect(b.save(entry)).rejects.toThrow(PreconditionFailedError)
    const results = await Promise.allSettled([a.save({ ...entry, body: 'a' }, base), b.save({ ...entry, body: 'b' }, base)])
    expect(results.filter(r => r.status === 'fulfilled')).toHaveLength(1)
    expect(results.find(r => r.status === 'rejected')?.reason).toBeInstanceOf(PreconditionFailedError)
    const winner = (await b.get(entry))!
    await a.remove(winner)
    expect((await b.sync([winner]))[0]?.document).toBeNull()
    await expect(b.save(entry, winner)).rejects.toThrow()
    await expect(a.save(entry)).rejects.toThrow()
  })

  it('rejects vault substitution, rollback, and altered revisions', async () => {
    const { a, b, store, key } = await clients()
    const base = await a.save(entry)
    const path = (await store.list(''))[0]!
    const first = (await store.get(path))!
    const latest = await b.save({ ...entry, body: 'new' }, base)
    await expect(new MarkdownVault(store, key, 'other').get(entry)).rejects.toThrow()
    await store.put(path, first.bytes)
    await expect(a.sync([latest])).rejects.toThrow(IntegrityError)
    await store.put(path, utf8(JSON.stringify({ ...JSON.parse(fromUtf8(first.bytes)), revision: 7 })))
    await expect(b.get(entry)).rejects.toThrow(IntegrityError)
  })

  it('rejects unsafe IDs, duplicate messages, invalid headers and truncated transcripts', () => {
    expect(() => markdownPath({ ...entry, id: '../secret' })).toThrow()
    expect(() => encodeMarkdown({ ...chat, messages: [chat.messages[0]!, chat.messages[0]!] })).toThrow()
    expect(() => decodeMarkdown(encodeMarkdown(entry).replace('argo-md/1', 'argo-md/2'))).toThrow()
    expect(() => decodeMarkdown(encodeMarkdown(chat).slice(0,-2))).toThrow()
  })
})

it('projects the existing fixture into one entry and one 55-message conversation and refuses gaps', async () => {
  const source = await loadFixture('main')
  const key = await testDek()
  const { state } = await readVault(source, key)
  const { a, b } = await clients()
  const assets = new Map<string, AssetRef>()
  const id = 'conv-mixed'
  await expect(projectMarkdown(key, state, id, assets)).rejects.toThrow('Unresolved source media')
  for (const ref of mediaRefs(state.latest.get(id)!)) {
    const data = await decryptLLM1(key, (await source.get(ref.ref))!.bytes)
    assets.set(ref.ref, await a.upload('call.wav', 'audio/wav', data))
  }
  const note = await projectMarkdown(key, state, 'entry-text', assets)
  const conversation = await projectMarkdown(key, state, id, assets)
  await a.save(note)
  await a.save(conversation)
  expect((await b.get(note))?.document).toEqual(note)
  const copy = (await b.get(conversation))!.document!
  expect(copy).toEqual(conversation)
  expect(copy.kind === 'conversation' && copy.messages.length).toBe(55)
  expect(copy.assets[0]?.mime).toBe('audio/wav')
  state.latest.delete(messagesBatchId(id, 1))
  await expect(projectMarkdown(key, state, id, assets)).rejects.toThrow('Incomplete conversation')
  expect(source.writes).toBe(0)
})
