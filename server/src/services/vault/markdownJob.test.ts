import { describe, expect, it, vi } from 'vitest'
import { MarkdownJobs } from './markdownJob'

describe('server Markdown preparation', () => {
  it('keeps working without an app, deduplicates starts and scopes reads', async () => {
    let finish!: () => void
    const wait = new Promise<void>(resolve => {finish=resolve})
    const work = vi.fn(async () => wait)
    const jobs = new MarkdownJobs(work)
    const key = Buffer.alloc(32,7)
    const accepted = jobs.start('a',key)
    expect(accepted).toMatchObject({state:'running'})
    expect(jobs.start('a',Buffer.alloc(32,3))).toEqual(accepted)
    expect(jobs.status('b')).toEqual({state:'idle'})
    const other = Buffer.alloc(32,5)
    expect(jobs.start('b',other)).toBeNull()
    expect(other.equals(Buffer.alloc(32))).toBe(true)
    await vi.waitFor(()=>expect(work).toHaveBeenCalledOnce())
    expect(key.equals(Buffer.alloc(32))).toBe(true)
    finish()
    await vi.waitFor(()=>expect(jobs.status('a')).toMatchObject({state:'prepared'}))
    expect(new MarkdownJobs(work).status('a')).toEqual({state:'idle'})
  })
  it('never reports an omitted asset as complete',async()=>{
    const jobs = new MarkdownJobs(async (_uid,_key,v)=>{v.missing=8})
    jobs.start('a',Buffer.alloc(32))
    await vi.waitFor(()=>expect(jobs.status('a')).toMatchObject({state:'partial',missing:8}))
  })
  it('withholds internal failures and releases the slot for a retry',async()=>{
    const jobs = new MarkdownJobs(async ()=>{throw Error('sensitive')})
    jobs.start('a',Buffer.alloc(32))
    await vi.waitFor(()=>expect(jobs.status('a')).toMatchObject({state:'failed'}))
    expect(JSON.stringify(jobs.status('a'))).not.toContain('sensitive')
    expect(jobs.start('b',Buffer.alloc(32))).toMatchObject({state:'running'})
  })
})

import { Readable } from 'node:stream'
import type { S3Client } from '@aws-sdk/client-s3'
import { copyWork } from './markdownJob'
import { MemoryObjectStore, commit, createVault, importDek, openField, readVault, seal }
  from './migrationRunner/vendor/argo-vault/src/index.ts'
import type { AccountState } from './catalogStore'

it('authenticates the source, catches up after an edit, and leaves the live pointer alone',async()=>{
  const bytes = Buffer.alloc(32,4)
  const key = await importDek(bytes)
  const source = new MemoryObjectStore()
  const empty = await createVault(source,key,{createdAtMs:1,keySlots:{}})
  async function write(id:string) {
    await commit(source,key,await readVault(source,key),{operationId:crypto.randomUUID(),deviceId:'phone',committedAtMs:10,
      records:[{t:'entry',id,createdAtMs:1,updatedAtMs:2,entryType:'text',wordCount:1,excludeFromShare:false,
        fields:{content:await seal(key,'sample','journals.content')},prompts:[],meta:{},attachments:[],graph:null,links:[]}]})
    return readVault(source,key)
  }
  let snapshot = await write('one')
  const store = { getAccount:async()=>({uid:'owner',backend:'vault',storageKind:'argo_s3',
    vaultId:empty.header.vaultId,storageGeneration:1,headRevision:snapshot.revision,
    headManifestSha256:snapshot.pointer!.manifestSha256} as AccountState) }
  const saved = new Map<string,Buffer>()
  const client = {send:async(cmd:any)=>{
    const name = cmd.input.Key.slice('users/owner/'.length)
    if(cmd.input.Body){
      expect(name.startsWith('vault/staging/markdown/')).toBe(true)
      saved.set(name,cmd.input.Body)
      if(saved.size===1) snapshot=await write('two')
      return {}
    }
    const data = saved.get(name) ?? (await source.get(name))?.bytes
    if(!data) throw Object.assign(Error(),{name:'NoSuchKey'})
    return {ETag:'test',ContentLength:data.length,Body:Object.assign(Readable.from([data]),{transformToByteArray:async()=>data})}
  }} as unknown as S3Client
  const jobs = new MarkdownJobs(copyWork(store,client,'bucket'))
  jobs.start('owner',Buffer.alloc(32,9))
  await vi.waitFor(()=>expect(jobs.status('owner')).toMatchObject({state:'failed'}))
  expect(saved.size).toBe(0)
  jobs.start('owner',bytes)
  await vi.waitFor(()=>expect(jobs.status('owner')).toMatchObject({state:'prepared',attempt:2,revision:2,done:2}))
  const hash=snapshot.pointer!.manifestSha256
  const wire=JSON.parse(saved.get('vault/staging/markdown/1/'+hash+'/index')!.toString())
  const index=JSON.parse(await openField(key,wire.envelope,'argo-md/1|'+empty.header.vaultId+'|index|'+hash+'|1'))
  expect(Object.keys(index.documents)).toHaveLength(2)
  expect((await readVault(source,key)).revision).toBe(2)
})
