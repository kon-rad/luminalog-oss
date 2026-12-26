import { auth } from '@/lib/firebase'
import { errorFor402, textAIHeaders } from '@/lib/api/client'
import { creditsHeaders, resolveTags, type RequestTags } from '@/lib/credits/headers'

// SSE client for the M5 streaming chat route (design §1/§2 M5-T1). Unlike
// `apiPost`/`apiPostRaw` (JSON-only), this reads a `text/event-stream` body
// token-by-token via the Streams API, so it's a bespoke fetch rather than a
// reuse of the JSON client. Same auth story: Bearer ID token, force-refresh +
// retry once on a 401. The chat doc must already exist server-side, the
// server streams deltas while the client persists encrypted messages.

export interface StreamChatOptions {
  companion?: { id: string; voice: boolean }
  onSearch?: (active: boolean) => void
  onDelta: (delta: string) => void
  signal?: AbortSignal
  history?: { role: string; content: string }[]
  context?: { now?: string; name?: string; bio?: string; profile?: Record<string, string>; todayContext?: string; journalContext?: string; recentThreads?: string; aboutMe?: string[]; memoryContext?: string; focalEntry?: string }
  messageId?: string
  /**
   * Id of the user action behind this request. Pass the same id when the
   * person retries a failed send so the server sees one action, not two.
   */
  operationId?: string
}

async function getIdToken(forceRefresh: boolean): Promise<string> {
  const user = auth.currentUser
  if (!user) throw new Error('streamChat: no signed-in user')
  const token = await user.getIdToken(forceRefresh)
  if (auth.currentUser?.uid !== user.uid) throw new Error('Account changed. Please retry.')
  return token
}

function doPost(
  token: string,
  chatId: string,
  message: string | undefined,
  journalId: string | undefined,
  opts: StreamChatOptions,
  tags: RequestTags,
): Promise<Response> {
  const command = /^(?:(?:can|could) you )?(?:please )?(?:search (?:the )?(?:web|internet|online)|look online|web search)(?: for| about)?(?:[:,] *| +)(.+)$/i
  const webQuery = message && command.exec(message.trim())?.[1].trim()
  const voice = opts.companion?.voice
  return fetch(voice ? '/api/ai/voice-turn' : '/api/ai/chat', {
    method: 'POST',
    headers: {
      authorization: `Bearer ${token}`,
      ...textAIHeaders('/api/ai/chat'),
      ...creditsHeaders('/api/ai/chat', tags),
      'content-type': 'application/json',
      accept: 'text/event-stream',
    },
    body: JSON.stringify({
      chatId,
      ...(message === undefined ? (voice ? { isOpening: true } : { opening: true }) : { message }),
      ...(webQuery && webQuery.length <= 300 ? { webQuery } : {}),
      history: opts.history ?? [],
      ...(opts.companion ? {
        personaId: opts.companion.id, shareBiography: false, shareJournal: false, shareMemories: false,
        ...(voice ? { useConversationModel: true, savedCompanionCall: true } : {}),
      } : opts.context),
      ...(webQuery ? { aboutMe: undefined } : {}),
      ...(opts.messageId ? { messageId: opts.messageId } : {}),
      ...(journalId && !opts.companion ? { journalId } : {}),
    }),
    signal: opts.signal,
  })
}

// Sentinel wrapper so a real in-band `{"error":"..."}` frame propagates as a
// thrown Error, while any other parse/callback failure falls through to the
// non-JSON-fallback path below (never silently swallowed, never mistaken for
// a delta).
class StreamError extends Error {}

/** Returns `true` once the `[DONE]` sentinel is seen (caller should stop reading). */
function handleLine(line: string, { onDelta, onSearch }: StreamChatOptions): boolean {
  if (!line.startsWith('data: ') && !line.startsWith('data:')) return false
  const payload = (line.startsWith('data: ') ? line.slice(6) : line.slice(5)).trim()
  if (!payload) return false
  if (payload === '[DONE]') return true

  let parsed: unknown
  try {
    parsed = JSON.parse(payload)
  } catch {
    onDelta(payload)
    return false
  }
  if (parsed && typeof parsed === 'object') {
    const frame = parsed as { delta?: unknown; error?: unknown; tool?: unknown; active?: unknown }
    if (typeof frame.error === 'string') throw new StreamError(frame.error)
    if (frame.tool === 'web' && typeof frame.active === 'boolean') onSearch?.(frame.active)
    else if (typeof frame.delta === 'string' && frame.delta) onDelta(frame.delta)
  } else {
    onDelta(payload)
  }
  return false
}

/**
 * POST a user message to the streaming `/api/ai/chat` forwarder and invoke
 * `onDelta` for each token as it arrives. The chat doc (`chatId`) must already
 * exist. Resolves once the server sends `[DONE]`; rejects
 * on a non-2xx response (after one 401 retry) or an in-band `{"error":...}`
 * frame. Pass `signal` to cancel the underlying fetch/read on unmount.
 */
export async function streamChat(
  chatId: string,
  message: string | undefined,
  journalId: string | undefined,
  opts: StreamChatOptions,
): Promise<void> {


  const uid = auth.currentUser?.uid
  let token = await getIdToken(false)
  // Resolved once so the 401 retry below sends the same operation id.
  const tags = resolveTags('/api/ai/chat', { operationId: opts.operationId })
  let res = await doPost(token, chatId, message, journalId, opts, tags)

  if (res.status === 401) {
    if (auth.currentUser?.uid !== uid) throw new Error('Account changed. Please retry.')
    token = await getIdToken(true)
    res = await doPost(token, chatId, message, journalId, opts, tags)
  }

  // Mirrors apiPost: a 402 is surfaced as a typed error (ProRequiredError or
  // AllowanceError) so the chat UI can show the upgrade or allowance state
  // instead of a generic "chat 402". Never retried, since a fresh token cannot
  // fix it. A chat send is always a user action.
  if (res.status === 402) throw await errorFor402('/api/ai/chat', res, 'user')

  if (!res.ok) throw new Error(`chat ${res.status}`)
  if (!res.body) throw new Error('Missing response stream')

  const reader = res.body.getReader()
  const decoder = new TextDecoder()
  let buf = ''

  try {
    for (;;) {
      const { done, value } = await reader.read()
      if (done) throw new Error('Reply interrupted before completion')
      buf += decoder.decode(value, { stream: true })

      const lines = buf.split('\n')
      buf = lines.pop() ?? ''

      for (const rawLine of lines) {
        const line = rawLine.endsWith('\r') ? rawLine.slice(0, -1) : rawLine
        if (line.trim() === '') continue
        if (handleLine(line, opts)) return
      }
    }
  } finally {
    reader.releaseLock()
  }
}
