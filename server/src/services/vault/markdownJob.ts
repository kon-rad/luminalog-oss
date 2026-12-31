import { randomUUID } from 'node:crypto'
import { ListObjectsV2Command, type S3Client } from '@aws-sdk/client-s3'
import type { CatalogStore } from './catalogStore'
import { prepareMarkdown } from './markdownStorage'
import { vaultRootForUid } from './objectUrls'
import { createS3VaultStore } from './migrationRunner/s3Store'
import {
  allMediaRefs, encodeMarkdown, importDek, isEntry, isConversation, isMessages, liveRecords,
  markdownPath, projectMarkdown, readVault, sealField, sha256Hex, utf8, type AssetRef,
} from './migrationRunner/vendor/argo-vault/src/index.ts'

type View = { runId: string, state: 'running'|'prepared'|'partial'|'failed', stage: string,
  done: number, total: number, missing: number, revision: number, attempt: number }
type Work = (uid: string, key: CryptoKey, view: View) => Promise<void>

// Single API process. Only counters survive completion. A process restart requires a new unlock.
export class MarkdownJobs {
  private active?: string
  private views = new Map<string, View>()
  constructor(private work: Work) {}
  status(uid: string) { return { ...(this.views.get(uid) ?? { state:'idle' }) } }
  start(uid: string, bytes: Buffer) {
    if (this.active) {
      bytes.fill(0)
      return this.active === uid ? this.status(uid) : null
    }
    this.active = uid
    const v: View = { runId:randomUUID(),state:'running',stage:'snapshot',done:0,total:0,missing:0,revision:0,attempt:0 }
    this.views.set(uid,v)
    void this.run(uid,bytes,v)
    return this.status(uid)
  }
  private async run(uid:string, bytes:Buffer, v:View) {
    try {
      const key = await importDek(bytes).finally(() => bytes.fill(0))
      await this.work(uid,key,v)
      v.state = v.missing ? 'partial' : 'prepared'
    } catch {
      v.state = 'failed'
    } finally {
      bytes.fill(0)
      this.active = undefined
    }
  }
}

// Limit this temporary route to owners with an encrypted staging document from before rollout.
export async function eligible(client:S3Client, Bucket:string, uid:string, generation:number) {
  const Prefix = vaultRootForUid(uid) + 'vault/staging/markdown/' + generation + '/'
  let ContinuationToken: string | undefined
  do {
    const page = await client.send(new ListObjectsV2Command({ Bucket,Prefix,ContinuationToken }))
    if (page.Contents?.some(o => o.Key && /^[a-f0-9]{64}\/documents\/[a-f0-9]{64}\/[a-f0-9]{64}$/.test(o.Key.slice(Prefix.length)) &&
      o.LastModified && o.LastModified.getTime() < Date.UTC(2026,11,31,22,0) && o.Size)) return true
    ContinuationToken = page.NextContinuationToken
  } while (ContinuationToken)
  return false
}

export function copyWork(store: Pick<CatalogStore,'getAccount'>, client:S3Client, bucket:string): Work {
  return async (uid,key,v) => {
    const source = createS3VaultStore({client,bucket,uid,readOnly:true,authorizePut:async()=>{throw Error()}})
    const media = new Map<string,AssetRef>()
    const missing = new Set<string>()
    const first = await store.getAccount(uid)
    if (!first?.vaultId || first.documentFormat || first.fileMode || first.backend !== 'vault' ||
        first.storageKind !== 'argo_s3' || first.writesPaused) throw Error()
    for (let attempt=1;attempt<=3;attempt++) {
      Object.assign(v,{attempt,stage:'snapshot',done:0,total:0,missing:0})
      const a = await store.getAccount(uid)
      if (!a || a.vaultId !== first.vaultId || a.storageGeneration !== first.storageGeneration ||
          a.documentFormat || a.fileMode || a.writesPaused || !a.headManifestSha256) throw Error()
      const manifest = a.headManifestSha256
      const revision = v.revision = a.headRevision
      const vaultId = first.vaultId
      const base = {format:'argo-md/1',vaultId,storageGeneration:a.storageGeneration,manifest,revision}
      const send = async (op:string, fields:object) => {
        // Only replay identical staged writes. Never retry authorization or integrity failures.
        for (let retry = 0; ; retry++) {
          try { return await prepareMarkdown(store,client,bucket,uid,{...base,op,...fields}) }
          catch (err) {
            const e = err as {code?:string; $metadata?:{httpStatusCode?:number}}
            if (retry >= 2 || !(['ETIMEDOUT','ECONNRESET'].includes(e.code ?? '') ||
                (e.$metadata?.httpStatusCode ?? 0) >= 500)) throw err
            await new Promise(resolve => setTimeout(resolve,1000 * (retry+1)))
          }
        }
      }
      const changed = async () => {
        const end = await store.getAccount(uid)
        if (!end || end.vaultId !== vaultId || end.storageGeneration !== a.storageGeneration ||
            end.fileMode || end.documentFormat || end.writesPaused || end.backend !== 'vault' ||
            end.storageKind !== 'argo_s3') throw Error()
        return end.headRevision !== revision || end.headManifestSha256 !== manifest
      }
      try {
        const snap = await readVault(source,key)
        if (snap.readOnly || snap.header.vaultId !== vaultId || snap.revision !== revision ||
            snap.pointer?.manifestSha256 !== manifest) throw Error()
        const refs = allMediaRefs(snap.state)
        const selected = new Map<string,AssetRef>()
        missing.clear()
        Object.assign(v,{stage:'media',done:0,total:refs.length})
        for (const {ref,sha256} of refs) {
          // Reuse only a previously verified immutable digest when catching up.
          let item = media.get(ref)
          if (!item || !sha256 || item.digest !== sha256) {
            const result = await send('copyMedia',{ref,sha:sha256})
            if ('missing' in result && result.missing) {
              missing.add(ref)
              v.missing++
              v.done++
              continue
            }
            if (!result.digest || typeof result.bytes !== 'number') throw Error()
            item = {digest:result.digest,bytes:result.bytes,name:result.digest,mime:'application/octet-stream'}
            media.set(ref,item)
          }
          selected.set(ref,item)
          v.done++
        }
        async function upload(text:string,address?:string) {
          const envelope = await sealField(key,text,'argo-md/1|'+vaultId+'|'+(address ?? 'index|'+manifest)+'|1')
          const bytes = Buffer.from(JSON.stringify({revision:1,envelope}))
          const reply = await send(address?'stageDocument':'stageIndex',
            { ...(address?{address}:{}),bytes:bytes.toString('base64') })
          const digest = await sha256Hex(bytes)
          if (reply.digest !== digest) throw Error()
          return digest
        }
        const records = liveRecords(snap.state)
        const docs = records.filter(row => isEntry(row) || isConversation(row))
        const documents: Record<string,string> = {}
        let messages = 0
        Object.assign(v,{stage:'documents',done:0,total:docs.length})
        for (const row of docs) {
          const doc = await projectMarkdown(key,snap.state,row.id,selected,missing)
          if (doc.kind === 'conversation') messages += doc.messages.length
          const address = await sha256Hex(utf8(markdownPath(doc)))
          if (documents[address]) throw Error()
          documents[address] = await upload(encodeMarkdown(doc),address)
          v.done++
        }
        if (messages !== records.filter(isMessages).reduce((n,row)=>n+row.messages.length,0)) throw Error()
        v.stage='index'
        if (await changed()) continue
        await upload(JSON.stringify({manifest,revision,documents,media:Object.fromEntries(selected),missing:[...missing]}))
        if (!await changed()) return
      } catch {
        if (!await changed()) throw Error()
      }
    }
    v.stage='source_changed'
    throw Error()
  }
}
