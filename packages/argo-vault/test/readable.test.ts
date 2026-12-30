import { it, expect } from 'vitest'
import { verifyReadable, importMarkdownFolder, importDek, MemoryObjectStore, MarkdownVault, sha256Hex,
  encodeMarkdown, utf8, type ReadableSource } from '../src/index.ts'

it('re-encrypts media, remaps links, checks completeness and refuses an occupied namespace', async () => {
  const bytes = new Uint8Array(8 * 1024 * 1024)
  const digest = await sha256Hex(bytes)
  const doc = encodeMarkdown({kind:'entry', id:'day', createdAtMs:1, updatedAtMs:2, title:'Test',
    body:'[video](../assets/'+digest+')', meta:{ media:{ original:digest } },
    assets:[{digest, name:'file.mov', bytes:bytes.length, mime:'video/quicktime'}]})
  const files = new Map([['entries/day.md',utf8(doc)],['assets/'+digest,bytes],
    ['PARTIAL.json',utf8(JSON.stringify({counts:{entries:1,conversations:0,messages:0,media:1,missingLegacyMedia:1}}))],
    ['missing-media.json',utf8('["journals/e/old"]')]])
  const source: ReadableSource = {paths:[...files.keys()],read:async path=>files.get(path)!}
  const key = await importDek(crypto.getRandomValues(new Uint8Array(32)))
  const store = new MemoryObjectStore()
  expect((await importMarkdownFolder(source,store,key,'test')).omissions).toBe(1)
  const vault = new MarkdownVault(store,key,'test')
  const saved = (await vault.get({kind:'entry',id:'day'}))!.document!
  const encrypted = saved.assets[0]!
  expect(encrypted.digest).not.toBe(digest)
  expect(saved.kind === 'entry' && saved.body.includes(encrypted.digest)).toBe(true)
  expect(await sha256Hex(await vault.download(encrypted))).toBe(digest)
  await expect(importMarkdownFolder(source,store,key,'test')).rejects.toThrow()
  bytes[0] = 1
  await expect(verifyReadable(source)).rejects.toThrow()
})
