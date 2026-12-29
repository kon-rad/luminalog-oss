import 'fake-indexeddb/auto'
import { execFileSync } from 'node:child_process'
import { mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { expect, it } from 'vitest'
import { toBase64, type MarkdownDocument } from '@argo/vault'
import { parseAccount, type VaultAccount } from '../sync/catalogClient'
import { MarkdownEntries } from './markdownEntries'
import { MarkdownRepository } from './markdown'

const vaultId = 'd16dbe9b-33f7-49a1-b8ad-e7e6e320f2e5'
const account = parseAccount({ backend: 'vault', storageKind: 'argo_s3', documentFormat: 'argo-md/1',
  vaultId, storageGeneration: 3, headRevision: 0 }) as VaultAccount

async function fixture() {
  const raw = crypto.getRandomValues(new Uint8Array(32))
  const key = await crypto.subtle.importKey('raw', raw, 'AES-GCM', false, ['encrypt', 'decrypt'])
  const uid = crypto.randomUUID()
  const store: Record<string, { bytes: string; etag: string }> = {}
  let loseReply = false
  const make = (generation = 3) => new MarkdownRepository(uid, { ...account, storageGeneration: generation }, () => key, async body => {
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
  const id = await repo.stage(doc, undefined, files.map(f => f.upload))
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
    const core = '../ios/LuminaLog/Core/'
    execFileSync('swiftc', [
      ...['VaultJSON','VaultEnvelope','VaultError','VaultFormat','VaultRecord','VaultState','VaultRecordViews'].map(f => core+'Vault/Format/'+f+'.swift'),
      ...['FieldCipher','EncryptedField','WrappedKey','MediaCipher','RecoveryCode'].map(f => core+'Crypto/'+f+'.swift'),
      ...['AIGeneration','Chat','ChatMessage','CognitiveMap','EmotionScore','JournalEntry','WordCount'].map(f => core+'Models/'+f+'.swift'),
      ...['MarkdownRepository','MarkdownJournalRepository','VaultRecordMapping'].map(f => core+'Vault/Repositories/'+f+'.swift'),
      core+'Persistence/JournalRepository.swift', '../ios/scripts/markdown/Peer.swift', '-o', dir+'/peer',
    ])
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
