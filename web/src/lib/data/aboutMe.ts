import { isGeneric, seal, type GenericRecord, type VaultRecord } from '@argo/vault'
import { auth } from '@/lib/firebase'
import { getCachedDEK } from '@/lib/crypto/dek'
import { listMemories } from '@/lib/vault/repo/memories'
import { applyPatch, type RecordPatch } from '@/lib/vault/sync/mutations'
import type { ProfileFact } from '@/lib/ai/aboutMe'
import { liveQuery } from '@/lib/vault/repo/live'
import { vaultRoute, vaultStream } from './runtime'

function owner(uid: string, key: CryptoKey | null): asserts key is CryptoKey {
  if (!key || auth.currentUser?.uid !== uid || key !== getCachedDEK()) throw new Error('Session changed')
}

export function watchFacts(uid: string, receive: (facts: ProfileFact[]) => void, fail: () => void) {
  const key = getCachedDEK()
  if (!key) { fail(); return () => {} }
  const deliver = (facts: ProfileFact[]) => {
    if (auth.currentUser?.uid === uid && getCachedDEK() === key) receive(facts)
    else fail()
  }
  return vaultStream(session => {
    if (session.uid !== uid || session.disposed) { fail(); return () => {} }
    return liveQuery(session, () => listMemories(session), deliver, fail)
  }, fail)
}

export async function correctFact(uid: string, fact: ProfileFact, value: string, end: boolean) {
  const key = getCachedDEK()
  owner(uid, key)
  const text = value.trim()
  if (!end && !text) throw new Error('Missing text')
  const changed = new Error('Memory changed. Refresh and try again.')
  await vaultRoute(async session => {
    if (session.uid !== uid || session.disposed) throw changed
    await session.reader.sync()
    const raw = await session.reader.get(fact.id)
    if (!raw || !isGeneric(raw as VaultRecord)) throw changed
    const record = raw as GenericRecord
    if (typeof record.rev !== 'number' || record.t !== 'memory' || record.meta?.status !== 'active' || record.meta.updatedAtMs !== fact.updated) throw changed
    const now = session.now()
    const patch: RecordPatch = {
      fields: { proposal: null, ...(end ? {} : { statement: await seal(session.dek(), text, 'userFacts.statement') }) },
      meta: { userAuthored: true, updatedAtMs: now, ...(end ? { status: 'invalidated', validToMs: now } : {}) },
      set: { updatedAtMs: now },
    }
    owner(uid, key)
    await session.engine.enqueue([{
      kind: 'upsert', id: fact.id, itemType: 'memory', baseRev: record.rev ?? null,
      result: applyPatch(record, patch), patch, onDivergence: 'drop', contentFields: [], baseFields: {},
    }])
  })
}
