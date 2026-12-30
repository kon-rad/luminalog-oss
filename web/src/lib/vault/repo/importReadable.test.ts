import 'fake-indexeddb/auto'
import { describe, expect, it } from 'vitest'
import { readFile, readdir } from 'node:fs/promises'
import { verifyReadable, convertSnapshot, plaintextSink, encodeMarkdown, utf8, type ReadableSource } from '@argo/vault'
import { createWorld } from '../sync/testing/harness'
import { importReadable } from './importReadable'

async function roundtrip(source: ReadableSource) {
  const archive = await verifyReadable(source)
  const { session } = (await createWorld({seed: 37})).device('restore')
  try {
    await importReadable(session,source,archive,()=>{},()=>{})
    const snap = await session.engine.head(true)
    const files = new Map<string, Uint8Array>()
    const counts = await convertSnapshot(session.store, session.dek(), snap, plaintextSink(async (p,b) => { files.set(p,b) }))
    const after = await verifyReadable({ paths:[...files.keys(),'COMPLETE.json'], read: async p =>
      p === 'COMPLETE.json' ? utf8(JSON.stringify({counts})) : files.get(p)! })
    expect(after.messages).toEqual(archive.messages)
    expect(after.records.length).toEqual(archive.records.length)
    expect([...after.assets.keys()].sort()).toEqual([...archive.assets.keys()].sort())
    for(const d of archive.documents) {
      const match = after.documents.find(x=>x.id === d.id)
      expect(match?.title === d.title).toBe(true)
      if(d.kind === 'conversation') expect(match?.kind === 'conversation' &&
        JSON.stringify(match.messages.map(m=>[m.id,m.text,m.author])) === JSON.stringify(d.messages.map(m=>[m.id,m.text,m.author]))).toBe(true)
      if(d.kind === 'entry') expect(match?.kind === 'entry' && match.body === d.body).toBe(true)
    }
    await expect(importReadable(session,source,archive,()=>{},()=>{})).rejects.toThrow('nonempty')
  } finally { session.dispose() }
}

describe('readable folder restore', () => {
  const common = { title:'Test', createdAtMs:1, updatedAtMs:2, assets:[] }
  const journal = new Map([
    ['entries/e.md', utf8(encodeMarkdown({ ...common, kind:'entry', id:'e', body:'first' }))],
    ['conversations/c.md', utf8(encodeMarkdown({ ...common, kind:'conversation', id:'c',
      messages:[{id:'m',author:'user',text:'turn',atMs:2}]}))],
    ['COMPLETE.json', utf8(JSON.stringify({counts:{entries:1,conversations:1,messages:1,media:0}}))],
  ])
  const source = { paths:[...journal.keys()], read:async (p:string)=>journal.get(p)! }
  it('imports, reopens and rejects a second import', async()=> { await roundtrip(source) })
  it('checks existing records before saving and never replaces an existing ID', async () => {
    const { session } = (await createWorld()).device('initialized')
    const entry = utf8(encodeMarkdown({ ...common, kind:'entry', id:'old', body:'original' }))
    const files = new Map([['entries/old.md', entry],
      ['COMPLETE.json',utf8(JSON.stringify({counts:{ entries:1, conversations:0, messages:0, media:0 }}))]])
    const old = { paths:[...files.keys()],read:async(p:string)=>files.get(p)! }
    try {
      await importReadable(session,old,await verifyReadable(old),()=>{},()=>{})
      const archive = await verifyReadable(source)
      await expect(importReadable(session,source,archive,()=>{},()=>{},()=>false)).rejects.toThrow('cancelled')
      expect((await session.engine.head(true)).revision).toBe(1)
      await importReadable(session,source,archive,()=>{},()=>{},(entries,chats)=>entries===1 && chats===0)
      const snap = await session.engine.head(true)
      expect(snap.state.latest.get('old')?.rev).toBe(1)
      expect(snap.state.latest.has('e')).toBe(true)
      await expect(importReadable(session,source,archive,()=>{},()=>{},()=>true)).rejects.toThrow('collision')
      expect((await session.engine.head(true)).revision).toBe(2)
    } finally { session.dispose() }
  })
  it('rejects missing and ambiguous paths', async()=> {
    for (const paths of [source.paths.slice(1),[...source.paths,'../other'],[...source.paths,'entries/E.md']])
      await expect(verifyReadable({...source, paths})).rejects.toThrow()
  })
  it.skipIf(!process.env.ARGO_TEST_EXPORT)('round trips an operator-supplied export locally',async()=>{
    const root=process.env.ARGO_TEST_EXPORT!
    const files=(await readdir(root,{recursive:true,withFileTypes:true})).filter(f=>f.isFile()&&!f.name.startsWith('.'))
    await roundtrip({paths:files.map(f=>[f.parentPath.slice(root.length+1),f.name].filter(Boolean).join('/')), read:async p=>new Uint8Array(await readFile(root+'/'+p))})
  },60000)
})
