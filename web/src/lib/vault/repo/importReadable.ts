import {
  commit, encryptLLM1, isChunkMap, isGeneric, liveRecords, mediaRefs, messagesBatchId, newObjectKey,
  packDocument, parseRecord, readAsset, seal, sha256Hex, type Attachment,
  type ReadableJournal, type ReadableSource, type RecordDraft,
} from '@argo/vault'
import type { VaultSession } from './session'

function check(ok: unknown): asserts ok {
  if (!ok) throw new Error('Invalid archive or destination changed')
}
type Row = Record<string, unknown>
function row(value: unknown): Row {
  check(value && typeof value === 'object' && !Array.isArray(value))
  return value as Row
}
function list(value: unknown): unknown[] {
  check(Array.isArray(value))
  return value
}
function string(value: unknown): string {
  check(typeof value === 'string')
  return value
}

export async function importReadable(session: VaultSession, source: ReadableSource, archive: ReadableJournal,
  guard: () => void, progress: (message: string) => void,
  confirmExisting?: (entries: number, conversations: number, retained: number) => boolean) {
  guard()
  await session.start()
  const key = session.dek()
  const engine = session.engine
  async function checkTarget() {
    guard()
    const a = await session.catalog.getAccount()
    guard()
    check(!session.disposed && a.backend === 'vault' && !a.writesPaused && !a.documentFormat &&
      !a.fileMode && a.vaultId === session.vaultId && a.minFormatVersion === 1 && !(await session.pending.list()).length)
    return a
  }
  const initial = await checkTarget()
  let snap = await engine.head(true)
  check(!snap.readOnly && snap.header.vaultId === session.vaultId)
  const prior = new Map(snap.state.latest)
  const existing = liveRecords(snap.state)
  const retained = new Set<string>()
  if (prior.size && !confirmExisting) throw new Error('nonempty')
  const groups: RecordDraft[][] = []
  const ids = new Set<string>()
  const uploads = new Map<string, { ref: string; digest: string; document: boolean; name: string }>()
  const missing = new Set(archive.missing)
  const fields = async (values: Row, prefix: string) => Object.fromEntries(await Promise.all(
    Object.entries(values).map(async ([name, value]) => [name, await seal(key, string(value), prefix + name)])))
  const optional = async (value: unknown, name: string) => value == null ? null : seal(key, string(value), name)
  function add(rows: Row[]) {
    check(rows.length <= 450)
    groups.push(rows.map(value => {
      const parsed = parseRecord({ ...value, rev: 1 })
      check(!ids.has(parsed.id) && parsed.id.length <= 256)
      if (prior.has(parsed.id)) throw new Error('collision')
      ids.add(parsed.id)
      const { rev, ...draft } = parsed
      return draft as RecordDraft
    }))
  }
  for (const doc of archive.documents) {
    guard()
    const meta = doc.meta ?? {}
    const original = row(meta.source ?? {})
    const media = row(meta.media ?? {})
    const common = { ...original, id: doc.id, createdAtMs: doc.createdAtMs, updatedAtMs: doc.updatedAtMs }
    const used = new Set<string>()
    function reference(old: string, document = false) {
      if (missing.has(old)) return null
      const digest = string(media[old])
      const asset = doc.assets.find(a => a.digest === digest)
      check(asset)
      used.add(digest)
      const id = JSON.stringify([digest, document ? asset.name : null])
      if (document) packDocument(asset.name, new Uint8Array())
      if (!uploads.has(id)) uploads.set(id, { ref: newObjectKey(), digest, document, name: asset.name })
      return uploads.get(id)!.ref
    }
    function attachments(values: unknown) {
      return list(values ?? []).flatMap(value => {
        const a = row(value)
        const ref = reference(string(a.ref), a.kind === 'document')
        if (!ref) return []
        return [{ ...a, ref, bytes: null, sha256: null, thumbnailSha256: null,
          thumbnailRef: a.thumbnailRef ? reference(string(a.thumbnailRef)) : null }]
      })
    }
    const extra = row(meta.extra ?? {})
    if (doc.kind === 'entry') {
      const suffix = string(meta.generatedSuffix ?? '')
      check(doc.body.endsWith(suffix))
      const content = doc.body.slice(0, doc.body.length - suffix.length)
      add([{ entryType: 'text', meta: {}, links: [], wordCount: null, graph: null, excludeFromShare: false,
        ...common, t: 'entry', attachments: attachments(original.attachments),
        fields: await fields({ ...extra, title: doc.title, content }, 'journals.'),
        prompts: await Promise.all(list(meta.prompts ?? []).map((p,i) => seal(key, string(p), 'journals.prompts.items.' + i))) }])
    } else {
      const sessions = list(original.sessions ?? []).map(value => {
        const s = row(value)
        const r = s.recording && row(s.recording)
        const ref = r ? reference(string(row(r).ref)) : null
        return { ...s, recording: ref ? { ...row(r), ref, bytes: null, sha256: null } : null }
      })
      const batches: Row[] = []
      const sizes = meta.batches ? list(meta.batches).map(b => row(b).count) :
        Array.from({ length: Math.ceil(doc.messages.length / 50) }, (_,i) => Math.min(50, doc.messages.length - 50*i))
      let offset = 0
      for (const count of sizes) {
        check(typeof count === 'number' && Number.isInteger(count) && count >= 0 && count <= 50)
        const batch = batches.length
        const messages = await Promise.all(doc.messages.slice(offset, offset + count).map(async m => {
          const info = m.meta ?? {}
          return { agentId: null, sessionId: null, inputMode: null, voiceSequence: null, ...info,
            id: m.id, author: m.author, atMs: m.atMs, text: await seal(key, m.text, 'messages.text'),
            modelUsage: await optional(info.modelUsage, 'messages.modelUsage'),
            promptDetails: await optional(info.promptDetails, 'messages.promptDetails'),
            sources: await Promise.all(list(info.sources ?? []).map(async v => {
              const source = row(v)
              return { ...source, title: await optional(source.title, 'messages.sources.title'),
                snippet: await optional(source.snippet, 'messages.sources.snippet') }
            })), attachments: attachments(info.attachments) }
        }))
        offset += count
        batches.push({ t: 'messages', id: messagesBatchId(doc.id, batch), batch, conversationId: doc.id, messages })
      }
      check(offset === doc.messages.length)
      add([{ kind: 'personal', journalId: null, mirrorId: null, interview: null, localModelId: null,
        ...common, t: 'conversation', sessions, batchCount: batches.length,
        fields: await fields({ ...extra, title: doc.title }, 'chats.') }, ...batches])
    }
    check(doc.assets.every(a => used.has(a.digest)))
  }
  for (const value of archive.records) {
    const record = row(value)
    const original = row(record.source ?? record)
    if (original.t === 'chunkmap') {
      check(isChunkMap(parseRecord(original)))
      add([original])
      continue
    }
    const lists = Object.fromEntries(await Promise.all(Object.entries(row(record.lists ?? {})).map(async ([name, values]) =>
      [name, await Promise.all(list(values).map((v,i) => seal(key, string(v), name + '.' + i)))])))
    const result = { ...original, fields: await fields(row(record.fields ?? {}), string(original.t) + '.'), lists }
    check(isGeneric(parseRecord(result)))
    const priorRecord = prior.get(string(original.id))
    if (priorRecord && priorRecord.t === original.t && ['profile','preferences'].includes(priorRecord.t)) {
      check(!retained.has(priorRecord.id))
      retained.add(priorRecord.id)
    } else add([result])
  }
  check(groups.length && new Set([...uploads.values()].map(u => u.digest)).size === archive.assets.size)
  if (prior.size && !confirmExisting?.(existing.filter(r => r.t === 'entry').length,
    existing.filter(r => r.t === 'conversation').length, retained.size)) throw new Error('cancelled')
  guard()
  const stored = new Map<string, { sha256: string; bytes: number }>()
  for (const upload of uploads.values()) {
    guard()
    progress('Encrypting media ' + (stored.size + 1) + ' of ' + uploads.size)
    const bytes = await readAsset(source, archive.assets.get(upload.digest)!)
    const encrypted = await encryptLLM1(key, upload.document ? packDocument(upload.name, bytes) : bytes)
    guard()
    await session.store.put(upload.ref, encrypted, { ifNoneMatch: '*' })
    const sha256 = await sha256Hex(encrypted)
    const saved = await session.store.get(upload.ref)
    check(saved && await sha256Hex(saved.bytes) === sha256)
    stored.set(upload.ref, { sha256, bytes: encrypted.length })
  }
  function bind(a: Attachment) {
    Object.assign(a, stored.get(a.ref))
    if (a.thumbnailRef) a.thumbnailSha256 = stored.get(a.thumbnailRef)!.sha256
  }
  const batches: RecordDraft[][] = []
  for (const group of groups) {
    for (const d of group) {
      if (d.t === 'entry') d.attachments.forEach(bind)
      if (d.t === 'messages') for (const m of d.messages) m.attachments.forEach(bind)
      if (d.t === 'conversation') for (const s of d.sessions)
        if (s.recording) Object.assign(s.recording, stored.get(s.recording.ref))
      for (const ref of mediaRefs(parseRecord({ ...d, rev: 1 }))) check(stored.has(ref.ref))
    }
    if (!batches.length || batches[batches.length-1]!.length + group.length > 450) batches.push([])
    batches[batches.length-1]!.push(...group)
  }
  const deviceId = await session.pending.deviceId()
  for (const [i, records] of batches.entries()) {
    progress('Saving batch ' + (i + 1) + ' of ' + batches.length)
    const a = await checkTarget()
    check(a.backend === 'vault' && a.storageGeneration === initial.storageGeneration && (!snap.pointer || a.storageGeneration === snap.storageGeneration) &&
      a.headRevision === snap.revision && a.headManifestSha256 === (snap.pointer?.manifestSha256 ?? null))
    guard()
    const saved = await commit(session.store, key, snap, { records, deviceId, operationId: crypto.randomUUID(),
      storageGeneration: a.storageGeneration, committedAtMs: Date.now() })
    check(saved.status === 'committed')
    snap = saved.snapshot
    await engine.reconcile()
  }
  const final = await engine.head(true)
  const end = await checkTarget()
  check(end.backend === 'vault' && end.headManifestSha256 === final.pointer?.manifestSha256 &&
    final.revision === snap.revision && final.state.latest.size === prior.size + ids.size &&
    [...prior].every(([id,old]) => final.state.latest.get(id)?.rev === old.rev) &&
    liveRecords(final.state).length === existing.length + ids.size && [...ids].every(id => final.state.latest.has(id)))
  return { added: ids.size, retained: retained.size }
}
