import {
  type ConversationRecord, type MarkdownDocument, type MarkdownMessage,
} from '@argo/vault'
import type { Chat, ChatMessage } from '@/lib/firestore/models'
import type { CreateChatInput } from './chats'
import { MarkdownConflict, type MarkdownRepository } from './markdown'

type Thread = Extract<MarkdownDocument, {kind: 'conversation'}>
const events = new EventTarget()
function requireThread(ok: unknown): asserts ok {
  if (!ok) throw new Error('Incomplete or conflicting conversation')
}

function model(uid: string, d: Thread): Chat {
  const s = d.meta?.source as Partial<ConversationRecord> | undefined
  return { id: d.id, userId: uid, title: d.title, kind: s?.kind === 'voice' ? 'voice' : 'text',
    personaId: s?.personaId, journalId: s?.journalId ?? undefined, mirrorId: s?.mirrorId ?? undefined,
    localModelID: s?.localModelId ?? undefined, createdAt: new Date(d.createdAtMs), lastMessageAt: new Date(d.updatedAtMs) }
}

function appended(d: Thread, m: MarkdownMessage): Thread {
  const prior = d.messages.find(row => row.id === m.id)
  if (prior) {
    requireThread(prior.author === m.author && prior.text === m.text)
    return d
  }
  if (m.id === 'opening' && d.messages.length) return d
  return { ...d, messages: [...d.messages, m], updatedAtMs: Math.max(d.updatedAtMs, m.atMs) }
}

export class MarkdownChats {
  constructor(readonly uid: string, private readonly files: MarkdownRepository) {}

  private async heads(id?: string) {
    const conflicts = await this.files.resume()
    const conflict = conflicts.find(c => c.draft.kind === 'conversation' && c.draft.id === id)
    if (conflict) throw conflict
    return this.files.refresh()
  }

  private async base(id: string, hosted = false, writing = false) {
    // Stage against a verified cached head before attempting network I/O.
    // Never fork a second write from an unacknowledged local draft.
    const cached = writing && !(await this.files.pending()).length ? await this.files.reopen() : []
    const heads = cached.some(h => h.kind === 'conversation' && h.id === id) ? cached : await this.heads(id)
    const head = heads.find(h => h.kind === 'conversation' && h.id === id)
    requireThread(head?.document?.kind === 'conversation')
    if (hosted) requireThread(model(this.uid, head.document).localModelID === undefined)
    return { head, doc: head.document }
  }

  async get(id: string) {
    const d = (await this.heads(id)).find(h => h.kind === 'conversation' && h.id === id)?.document
    return d?.kind === 'conversation' ? model(this.uid, d) : null
  }

  async list(uid: string) {
    requireThread(uid === this.uid)
    return (await this.heads()).flatMap(h => h.document?.kind === 'conversation' ? [model(uid, h.document)] : [])
      .sort((a,b) => +b.lastMessageAt - +a.lastMessageAt)
  }

  async messages(id: string, hosted = false): Promise<ChatMessage[]> {
    const { doc } = await this.base(id, hosted)
    return doc.messages.map(m => {
      requireThread(m.author === 'user' || m.author === 'assistant')
      return { id: m.id, role: m.author, text: m.text, createdAt: new Date(m.atMs),
        sources: m.meta?.sources as ChatMessage['sources'] }
    })
  }

  watch<T>(read: () => Promise<T>, send: (v: T) => void, fail?: (e: unknown) => void) {
    let active = true, seq = 0
    const run = () => {
      const n = ++seq
      void read().then(v => { if (active && n === seq) send(v) }, e => { if (active && n === seq) fail?.(e) })
    }
    events.addEventListener('change', run)
    const timer = setInterval(run, 30000)
    run()
    return () => { active = false; clearInterval(timer); events.removeEventListener('change', run) }
  }

  async create(input: CreateChatInput) {
    const id = (input.personaId ? 'companion-' : '') + crypto.randomUUID()
    const now = Date.now()
    await this.files.retry(await this.files.stage({ kind: 'conversation', id, title: input.title ?? 'New chat',
      createdAtMs: now, updatedAtMs: now, assets: [], messages: [], meta: { source: {
        kind: input.kind ?? 'text', personaId: input.personaId, journalId: input.journalId, sessions: [],
      } } }))
    events.dispatchEvent(new Event('change'))
    return id
  }

  async change(id: string, title: string | null) {
    const { head, doc } = await this.base(id, false, true)
    await this.files.retry(await this.files.stage(title === null ? null :
      { ...doc, title, updatedAtMs: Math.max(doc.updatedAtMs, Date.now()) }, head))
    events.dispatchEvent(new Event('change'))
  }

  async append(id: string, m: MarkdownMessage) {
    const { head, doc } = await this.base(id, true, true)
    const candidate = appended(doc, m)
    if (candidate === doc) return
    try {
      await this.files.retry(await this.files.stage(candidate, head))
    } catch (error) {
      const live = error instanceof MarkdownConflict && error.current?.document
      if (!(error instanceof MarkdownConflict) || !live || live.kind !== 'conversation' ||
          model(this.uid, live).localModelID !== undefined || live.messages.length < doc.messages.length ||
          doc.messages.some((row, i) => JSON.stringify(row) !== JSON.stringify(live.messages[i]))) throw error
      await this.files.resolve(error, appended(live, m))
    }
    events.dispatchEvent(new Event('change'))
  }
}
