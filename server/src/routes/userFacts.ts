import { permitsHostedConversation } from '../services/hostedConversation'
import { db } from '../middleware/firebaseAuth'
import { personaChatsCollection } from '../personas/schema'
import { Request, Response } from 'express'
import { chatCompletion, activeChatModel } from '../services/aiClient'
import { PROMPTS } from '../services/prompts'
import {
  parseUserFactsRequest, buildEntriesBlock, buildKnownFactsBlock, buildRejectedBlock, parseUserFactOps,
  parseGraphCandidateRecords,
} from '../services/userFacts'

/** Memory extraction runs on DeepSeek V4.1 Flash when Argo Managed AI is Venice (Konrad, 2026-12-13). */
export const USER_FACTS_VENICE_MODEL = 'deepseek-v4-1-flash-uncensored'

async function complete(systemPrompt: string): Promise<string> {
  const res = await chatCompletion(
    [
      { role: 'system', content: systemPrompt },
      { role: 'user', content: 'Return the operations now as strict JSON.' },
    ],
    { response_format: { type: 'json_object' }, veniceModel: USER_FACTS_VENICE_MODEL },
  )
  if (!res.ok) throw new Error(`AI error: ${res.status}`)
  const data = (await res.json()) as { choices: Array<{ message: { content: string } }> }
  return data.choices[0]?.message?.content ?? ''
}

/**
 * "What Argo knows": turns a batch of plaintext entries plus the user's known facts
 * into validated operations (add, update, confirm, invalidate).
 * Spec: docs/superpowers/specs/2026-09-28-user-facts-design.md (workspace root).
 *
 * Zero-knowledge: the client sends the batch as PLAINTEXT and owns decisions,
 * encryption and storage. Conversation ownership and routing metadata are checked in Firestore. The request body
 * is never logged. Synchronous: input is bounded, so it is one model call. No
 * fallback on failure: a made-up fact stored as memory is worse than none.
 */
export async function userFactsHandler(req: Request, res: Response): Promise<void> {
  const parsed = parseUserFactsRequest(req.body)
  if ('error' in parsed) {
    res.status(400).json({ error: parsed.error }); return
  }
  try {
    const chatIds = new Set<string>()
    for (const entry of parsed.entries) {
      const ref = /^(?:chat|call|lifeStory):(.*)$/.exec(entry.id)
      if (ref) chatIds.add(ref[1])
      else if (entry.sourceKind && entry.sourceKind !== 'journal') chatIds.add(entry.id)
    }
    const personaId = req.body?.personaId
    if (personaId !== undefined && (typeof personaId !== 'string' || !personaId || personaId.includes('/') || parsed.entries.some(e => !/^(chat|call):/.test(e.id)) || parsed.includeGraphCandidates)) {
      res.status(400).json({ error: 'Invalid persona memory request' }); return
    }
    const allowed = await Promise.all(Array.from(chatIds, async id => {
      if (personaId === undefined) return permitsHostedConversation((req as any).uid, id)
      if (!id || id.includes('/')) return false
      const [snap] = await db.getAll(db.collection(personaChatsCollection()).doc(id), { fieldMask: ['userId', 'personaId', 'localModelID', 'personaMemoryDeleting'] })
      const data = snap.data()
      return data?.userId === (req as any).uid && data?.personaId === personaId && data?.personaMemoryDeleting !== true && !Object.prototype.hasOwnProperty.call(data, 'localModelID')
    }))
    if (allowed.includes(false)) {
      res.status(403).json({ error: 'Hosted AI is unavailable for this conversation' })
      return
    }
    const systemPrompt = PROMPTS.userFacts({
      entriesBlock: buildEntriesBlock(parsed.entries),
      knownFactsBlock: buildKnownFactsBlock(parsed.facts),
      rejectedBlock: buildRejectedBlock(parsed.rejected),
      includeGraphCandidates: parsed.includeGraphCandidates,
    })
    const beatIdsByEntry = new Map<string, Set<string>>()
    for (const entry of parsed.entries) {
      if (entry.beats && entry.beats.length > 0) {
        beatIdsByEntry.set(entry.id, new Set(entry.beats.map(b => b.id)))
      }
    }
    const ctx = {
      entryIds: new Set(parsed.entries.map(e => e.id)),
      refs: new Set(parsed.facts.map(f => f.ref)),
      beatIdsByEntry,
    }
    let reply = await complete(systemPrompt)
    let ops = parseUserFactOps(reply, ctx)
    if (!ops) {
      reply = await complete(systemPrompt)
      ops = parseUserFactOps(reply, ctx)
    }
    if (!ops) {
      res.status(502).json({ error: 'User facts extraction failed' }); return
    }
    res.json(parsed.includeGraphCandidates
      ? { ops, model: activeChatModel(), graphCandidates: parseGraphCandidateRecords(reply, parsed.entries) }
      : { ops, model: activeChatModel() })
  } catch (err: any) {
    // Message only: never the request, which is the user's journal in plaintext.
    console.error('[ai/user-facts]', err?.message ?? 'unknown error')
    res.status(502).json({ error: 'User facts extraction failed' })
  }
}
