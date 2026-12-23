import { execFileSync } from 'node:child_process'
import { expect, it } from 'vitest'
import { fromUtf8, importDek, MarkdownVault, MemoryObjectStore, toBase64, type MarkdownDocument } from '../src/index.ts'

it.skipIf(process.platform !== 'darwin')('Swift opens, edits and reseals TypeScript Markdown heads', () => run(), 90000)

async function run() {
  const raw = crypto.getRandomValues(new Uint8Array(32))
  const vault = 'test-vault'
  const common = { title: '📖', createdAtMs: 1, updatedAtMs: 2, assets: [], meta: { flag: true } }
  const samples: MarkdownDocument[] = [
    { ...common, kind: 'entry', id: 'a', body: 'One\r\nTwo' },
    { ...common, kind: 'conversation', id: 'b', messages: [{ id: '1', author: 'user', text: 'hello', atMs: 2 }] },
  ]
  for (const doc of samples) {
    const store = new MemoryObjectStore()
    const client = new MarkdownVault(store, await importDek(raw), vault)
    const base = await client.save(doc)
    const path = (await store.list(''))[0]!
    const head = JSON.parse(fromUtf8((await store.get(path))!.bytes))
    const input = JSON.stringify({ key: toBase64(raw), vault, id: doc.id, kind: doc.kind, head })
    const bytes = execFileSync('swift', ['test/MarkdownPeer.swift'], { input })
    await store.put(path, bytes, { ifMatch: base.etag })
    const next = (await client.sync([base]))[0]!
    expect(next.revision).toBe(2)
    expect(next.document).toEqual({ ...doc, updatedAtMs: 3, ...(doc.kind === 'entry'
      ? { body: doc.body + '\nSwift ✍️' }
      : { messages: [...doc.messages, { id: 'swift', author: 'user', text: 'Swift ✍️', atMs: 3 }] }) })
  }
}
