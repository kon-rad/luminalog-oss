// Score a finalized entry with Hume and write `journals/{id}.emotion`.
// Best-effort + idempotent: never throws into the caller; skips if already scored.
// No route or job calls this at present (Hume scoring is disabled); it stays store-aware
// so that enabling it again cannot write to Firestore for an account on the vault.
import crypto from 'node:crypto'
import { EMOTION_DETECTION_ENABLED } from '../featureFlags'
import { db } from '../middleware/firebaseAuth'
import { scoreText, scoreAudio, topN } from './humeService'
import admin from 'firebase-admin'
import { accountBackend } from './vault/accountBackend'

const GRAPH_UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/

export interface ScoreEntryArgs {
  uid: string
  journalId: string
  content: string
  data: Record<string, any>
  /** Returns the decrypted audio bytes for this entry (video already de-muxed), or null. */
  downloadAudio: () => Promise<Buffer | null>
  force?: boolean
}

function mergeScores(a: Record<string, number>, b: Record<string, number>): Record<string, number> {
  const out: Record<string, number> = { ...a }
  for (const [k, v] of Object.entries(b)) out[k] = out[k] == null ? v : (out[k] + v) / 2
  return out
}

export async function scoreEntryEmotion(args: ScoreEntryArgs): Promise<void> {
  if (!EMOTION_DETECTION_ENABLED) return
  try {
    if (args.data?.emotion && !args.force) return
    // Defense-in-depth: routes already verify ownership, but never write across
    // tenants even if a mismatched journalId is supplied.
    if (args.data?.userId && args.data.userId !== args.uid) return

    // An account on the vault has no `journals/{id}` document the server may write.
    // Skip before any scoring call. If the catalog cannot be read the lookup throws
    // and the catch below ends the attempt without a write. No database configured:
    // this resolves 'firestore' with no I/O.
    if ((await accountBackend(args.uid)) === 'vault') return

    const media: Array<{ kind?: string }> = args.data?.media ?? []
    const hasAudio = media.some(m => m.kind === 'audio' || m.kind === 'video')

    // Text and audio jobs are independent: run them concurrently.
    const [text, audio] = await Promise.all([
      scoreText(args.content),
      hasAudio
        ? args.downloadAudio().then(buf => (buf ? scoreAudio(buf) : null))
        : Promise.resolve(null),
    ])

    if (!text && !audio) return

    const scores = text && audio ? mergeScores(text.scores, audio.scores)
      : (text?.scores ?? audio!.scores)
    const source = text && audio ? 'text+audio' : text ? 'text' : 'audio'

    const emotion = {
      source,
      scores,
      top: topN(scores, 10),
      model: 'hume:expression-measurement',
      scoredAt: new Date().toISOString(),
    }

    const journalRef = db.collection('journals').doc(args.journalId)
    await db.runTransaction(async tx => {
      const journalSnap = await tx.get(journalRef)
      const journalData = journalSnap.data()
      if (!journalData) return
      const ownerUid = (journalData.userId as string | undefined) ?? args.uid
      if (ownerUid !== args.uid) return

      const registryRef = db
        .collection('userFacts')
        .doc(ownerUid)
        .collection('graphSourceRegistry')
        .doc(`journal_${args.journalId}`)
      const registrySnap = await tx.get(registryRef)
      if (registrySnap.exists && registrySnap.data()?.deleted === true) return

      if (registrySnap.exists) {
        tx.update(journalRef, {
          // Rotate on metadata writes too, so future consumers conservatively
          // invalidate observations when the source document changes.
          graphSourceGeneration: admin.firestore.FieldValue.increment(1),
          emotion,
        })
        tx.update(registryRef, {
          generation: admin.firestore.FieldValue.increment(1),
        })
      } else {
        const incarnation =
          typeof journalData.graphSourceIncarnation === 'string' && GRAPH_UUID_RE.test(journalData.graphSourceIncarnation)
            ? journalData.graphSourceIncarnation
            : crypto.randomUUID().toLowerCase()
        const prevGen = journalData.graphSourceGeneration
        const nextGen = Number.isInteger(prevGen) && prevGen >= 1 ? prevGen + 1 : 1
        tx.update(journalRef, {
          graphSourceIncarnation: incarnation,
          graphSourceGeneration: nextGen,
          emotion,
        })
        tx.set(registryRef, { incarnation, generation: nextGen, deleted: false })
      }
    })
  } catch (err) {
    console.error('[entryEmotion] scoring failed (entry kept)', err)
  }
}
