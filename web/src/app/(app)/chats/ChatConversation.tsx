'use client'

import { useCallback, useEffect, useMemo, useRef, useState } from 'react'
import type { CSSProperties, KeyboardEvent } from 'react'
import { useRouter } from 'next/navigation'
import Link from 'next/link'
import { ArrowLeft, ChevronDown, Loader2, Send } from 'lucide-react'
import { auth } from '@/lib/firebase'
import { getCachedDEK } from '@/lib/crypto/dek'
import * as journalChats from '@/lib/data/chats'
import * as journalTurns from '@/lib/data/conversation'
import { streamChat } from '@/lib/api/chat'
import { aiRefusal, type AIRefusal } from '@/lib/credits/refusal'
import AIRefusalNotice from '@/components/app/AIRefusalNotice'
import type { Chat, ChatMessage } from '@/lib/firestore/models'
import { loadPersonaProfile, speakReply, type PersonaCallProfile } from './CallControls'
import PersonaVideoCall from './PersonaVideoCall'
import EmptyState from '@/components/app/EmptyState'
import { PcmAudioQueue, type PcmClip } from '@/lib/avatar/pcmPlayer'
import { PremiumVideo } from '@/lib/avatar/premium'
import { SentenceChunker } from '@/lib/avatar/sentenceChunker'
import { resolveKokoroVoice, synthesizePersonaSpeech } from '@/lib/avatar/voiceSpeechClient'

interface PendingUser {
  text: string
  // Stable across retries so the encrypted write is idempotent.
  id: string
}

interface FailedSend {
  text: string
  id: string
}

/**
 * The auto-title heuristic (design §2 M5-T3): first line, trimmed; clipped to
 * 40 chars with a trailing ellipsis (U+2026) when longer.
 */
function deriveChatTitle(text: string): string {
  const firstLine = (text.split(/\r?\n/)[0] ?? '').trim()
  if (firstLine.length > 40) return `${firstLine.slice(0, 40).trim()}…`
  return firstLine
}

type CompanionStore = Pick<typeof import('@/lib/data/chats'), 'streamMessages' | 'takeFreshTextChat' | 'getChat'>
  & Pick<typeof import('@/lib/data/conversation'), 'readHistory' | 'saveMessage'>

export default function ChatConversation({ chatId, store }: { chatId: string; store?: CompanionStore }) {
  const { streamMessages, takeFreshTextChat } = store ?? journalChats
  const { readHistory, saveMessage } = store ?? journalTurns
  const { conversationContext } = journalTurns
  const { updateChatTitle } = journalChats
  const router = useRouter()

  const [chat, setChat] = useState<Chat | null>(null)
  const [chatLoaded, setChatLoaded] = useState(false)
  const [ownerMismatch, setOwnerMismatch] = useState(false)
  const [messages, setMessages] = useState<ChatMessage[]>([])
  const [hasLoaded, setHasLoaded] = useState(false)

  const [draft, setDraft] = useState('')
  const [responding, setResponding] = useState(false)
  const [awaitingFirstToken, setAwaitingFirstToken] = useState(false)
  const [searchingWeb, setSearchingWeb] = useState(false)
  const [streamingReply, setStreamingReply] = useState<string | null>(null)
  const [pendingUser, setPendingUser] = useState<PendingUser | null>(null)
  const [failedSend, setFailedSend] = useState<FailedSend | null>(null)

  const [openingFailed, setOpeningFailed] = useState(false)
  // Set when the server declined the request (no subscription, or this
  // month's AI allowance is used) instead of failing.
  const [refusal, setRefusal] = useState<AIRefusal | null>(null)
  const [isOpening, setIsOpening] = useState(false)
  // Persona video call profile, audio queue, and playback state.
  const [personaProfile, setPersonaProfile] = useState<PersonaCallProfile | null>(null)
  const personaProfileRef = useRef<PersonaCallProfile | null>(null)
  const [voiceMissing, setVoiceMissing] = useState(false)
  const [speaking, setSpeaking] = useState(false)
  const [syntheticSpeaking, setSyntheticSpeaking] = useState(false)
  const [voiceEngine, setVoiceEngine] = useState<'kokoro' | 'browser'>('kokoro')
  const [muted, setMuted] = useState(false)
  const pcmQueueRef = useRef<PcmAudioQueue | null>(null)
  const speechAbortRef = useRef<AbortController | null>(null)
  const titledRef = useRef(false)
  const abortControllerRef = useRef<AbortController | null>(null)
  const textareaRef = useRef<HTMLTextAreaElement | null>(null)
  const bottomRef = useRef<HTMLDivElement | null>(null)

  const premium = useRef<PremiumVideo | null>(null)
  const [videoFrame, setVideoFrame] = useState<string | null>(null)
  const [tier, setTier] = useState({active:false, text:''})
  useEffect(() => {
    if (!store || chat?.kind !== 'voice' || !chat.personaId || chat.localModelID !== undefined) return
    const video = new PremiumVideo(chat.personaId,(text,active)=>setTier({active,text}),setVideoFrame)
    premium.current = video
    const leave = () => { if (document.hidden) video.disable() }
    document.addEventListener('visibilitychange', leave)
    return () => {
      document.removeEventListener('visibilitychange', leave)
      video.disable()
      premium.current = null
    }
  }, [chat?.kind,chat?.personaId,chat?.localModelID,chatId,store])

  const ensurePcmQueue = useCallback(() => {
    if (!pcmQueueRef.current) {
      pcmQueueRef.current = new PcmAudioQueue({
        onSpeakingChange: active => setSpeaking(active),
      })
    }
    pcmQueueRef.current.prepareVideo = async clip => premium.current?.prepare(clip)
    return pcmQueueRef.current
  }, [])

  const interruptSpeech = useCallback(() => {
    speechAbortRef.current?.abort()
    speechAbortRef.current = null
    premium.current?.interrupt()
    pcmQueueRef.current?.stop()
    if (typeof window !== 'undefined') {
      window.speechSynthesis?.cancel()
    }
    setSyntheticSpeaking(false)
    setSpeaking(false)
  }, [])

  const getAnalyser = useCallback(() => pcmQueueRef.current?.getAnalyser() ?? null, [])
  const getSampleRate = useCallback(() => pcmQueueRef.current?.getSampleRate() ?? 24_000, [])
  const unlockAudio = useCallback(() => {
    ensurePcmQueue().unlock()
  }, [ensurePcmQueue])

  const toggleMute = useCallback(() => {
    setMuted(prev => {
      const next = !prev
      pcmQueueRef.current?.setMuted(next)
      if (next && typeof window !== 'undefined') {
        window.speechSynthesis?.cancel()
        setSyntheticSpeaking(false)
      }
      return next
    })
  }, [])

  // Load persona profile (portrait URL, Kokoro voice ID, tagline) as soon as a
  // companion voice call opens so the talking-head stage rigs immediately.
  useEffect(() => {
    const personaId = store && chat?.kind === 'voice' ? chat.personaId : undefined
    if (!personaId) {
      setPersonaProfile(null)
      personaProfileRef.current = null
      return
    }
    const controller = new AbortController()
    void loadPersonaProfile(personaId, controller.signal)
      .then(loaded => {
        if (!controller.signal.aborted && loaded) {
          personaProfileRef.current = loaded
          setPersonaProfile(loaded)
        }
      })
      .catch(() => {})
    return () => controller.abort()
  }, [chat?.kind, chat?.personaId, store])

  // Only a decoded, owned hosted conversation can send.
  useEffect(() => {
    let cancelled = false
    ;(async () => {
      try {
        // Guaranteed by KeyUnlockGate, which resolves the key before any
        // authenticated route renders. Fail closed if that ever changes.
        const dek = getCachedDEK()
        if (!dek) throw new Error('no encryption key loaded')
        const decoded = await (store ?? journalChats).getChat(chatId)
        if (cancelled) return
        if (!decoded || (store && !decoded.personaId)) {
          setChatLoaded(true)
          return
        }
        if (decoded.userId !== auth.currentUser?.uid) {
          // Defense-in-depth (FIX B), mirrors the owner-mismatch handling in
          // journal/[id]/page.tsx: security rules + fail-closed decoding
          // already protect against cross-tenant reads — this is just an
          // explicit client-side assertion.
          console.error('[chat] owner mismatch: chat.userId does not match current user')
          setOwnerMismatch(true)
        } else {
          setChat(decoded)
        }
      } catch (err) {
        console.error('[chat] failed to load chat doc:', err)
      } finally {
        if (!cancelled) setChatLoaded(true)
      }
    })()
    return () => {
      cancelled = true
    }
  }, [chatId, store])

  // Subscribe only after checking the owner and conversation type.
  useEffect(() => {
    setHasLoaded(false)
    setMessages([])
    if (store && (!chat?.personaId || chat.userId !== auth.currentUser?.uid)) return
    const unsubscribe = streamMessages(
      chatId,
      (msgs) => {
        setMessages(msgs)
        setHasLoaded(true)
      },
      (err) => {
        console.error('[chat] streamMessages error:', err)
        setHasLoaded(false)
      },
    )
    return unsubscribe
  }, [chatId, chat, store, streamMessages])

  // Another device can append while a send is in flight. Match the exact ID.
  useEffect(() => {
    if (pendingUser && messages.some(message => message.id === pendingUser.id)) {
      setPendingUser(null)
    }
  }, [messages, pendingUser])

  // Cancel any in-flight stream and dispose Web Audio on unmount.
  useEffect(() => {
    return () => {
      abortControllerRef.current?.abort()
      speechAbortRef.current?.abort()
      pcmQueueRef.current?.dispose()
      pcmQueueRef.current = null
      if (typeof window !== 'undefined') {
        window.speechSynthesis?.cancel()
      }
    }
  }, [])

  // Auto-scroll to the bottom on new persisted messages / streaming deltas /
  // state transitions that change what's visible at the tail of the list.
  useEffect(() => {
    bottomRef.current?.scrollIntoView({ behavior: 'smooth', block: 'end' })
  }, [messages, pendingUser, failedSend, awaitingFirstToken, streamingReply])

  const hasUserMessage = useMemo(() => messages.some((m) => m.role === 'user'), [messages])

  const hostedChatReady = useCallback(() => (
    chatLoaded && chat?.id === chatId && chat.userId === auth.currentUser?.uid && chat.localModelID === undefined &&
    (!!store || !chat.personaId)
  ), [chat, chatId, chatLoaded, store])

  const runStream = useCallback(async (text: string | undefined, messageId: string) => {
    if (!chat || !hostedChatReady() || abortControllerRef.current) return
    const key = getCachedDEK()
    const controller = new AbortController()
    abortControllerRef.current = controller
    const checkSession = () => {
      controller.signal.throwIfAborted()
      journalTurns.checkOwner(chat, key)
    }
    setOpeningFailed(false)
    setRefusal(null)
    setResponding(true)
    setIsOpening(text === undefined)
    setAwaitingFirstToken(true)
    try {
      const history = await readHistory(chat, key)
      checkSession()
      if (text === undefined && history.length) return
      if (history.some(m => m.id === messageId + '-reply')) return
      if (text !== undefined) await saveMessage(chat, key, messageId, 'user', text)
      const context = store ? undefined : await conversationContext(chat, key, text, history)
      checkSession()
      const isVoiceCall = !!(store && chat.kind === 'voice' && chat.personaId)
      const persona = isVoiceCall ? chat.personaId : undefined
      const profilePromise = persona && personaProfileRef.current?.id === persona
        ? Promise.resolve(personaProfileRef.current)
        : persona ? loadPersonaProfile(persona, controller.signal).catch(() => null) : Promise.resolve(null)

      // Stream sentence chunks into hosted open-source Kokoro TTS as LLM tokens arrive.
      const chunker = isVoiceCall ? new SentenceChunker() : null
      const speechController = isVoiceCall ? new AbortController() : null
      if (isVoiceCall) {
        interruptSpeech()
        speechAbortRef.current = speechController
        ensurePcmQueue().setMuted(muted)
        setVoiceMissing(false)
        setVoiceEngine('kokoro')
      }
      let hostedFailed = false
      let speechRefused = false
      const hostedPromises: Promise<PcmClip | null>[] = []
      const enqueueHostedSentence = (sentence: string) => {
        if (!isVoiceCall || !speechController || hostedFailed) return
        const queue = ensurePcmQueue()
        const clipPromise: Promise<PcmClip | null> = profilePromise.then(async loaded => {
          if (speechController.signal.aborted || hostedFailed) return null
          if (loaded) {
            personaProfileRef.current = loaded
            setPersonaProfile(loaded)
          }
          const voice = resolveKokoroVoice(loaded?.voiceId, loaded?.gender)
          try {
            return await synthesizePersonaSpeech({
              text: sentence,
              voice,
              personaId: persona,
              signal: speechController.signal,
            })
          } catch (err) {
            if (speechController.signal.aborted) return null
            const refused = aiRefusal(err)
            if (refused) {
              speechRefused = true
              setRefusal(refused)
            }
            hostedFailed = true
            return null
          }
        })
        hostedPromises.push(clipPromise)
        queue.enqueue(clipPromise)
      }

      let reply = ''
      await streamChat(chatId, text, chat.journalId, {
        onSearch: active => {
          checkSession()
          setSearchingWeb(active)
        },
        onDelta: delta => {
          checkSession()
          reply += delta
          setAwaitingFirstToken(false)
          setStreamingReply(reply)
          if (chunker) {
            for (const sentence of chunker.push(delta)) {
              enqueueHostedSentence(sentence)
            }
          }
        },
        signal: controller.signal,
        messageId: text === undefined ? undefined : messageId,
        operationId: text === undefined ? undefined : messageId,
        history: history.filter(m => m.id !== messageId).map(m => ({ role: m.role, content: m.text })),
        context,
        companion: store && chat.personaId ? { id: chat.personaId, voice: chat.kind === 'voice' } : undefined,
      })
      checkSession()
      if (!reply.trim()) throw new Error('Empty reply')
      await saveMessage(chat, key, text === undefined ? 'opening' : messageId + '-reply', 'assistant', reply)
      checkSession()
      if (isVoiceCall && speechController) {
        if (chunker && !hostedFailed) {
          for (const sentence of chunker.flush()) {
            enqueueHostedSentence(sentence)
          }
        }
        // If every hosted Kokoro chunk failed (non-402) and the call was not interrupted,
        // fall back cleanly to browser speechSynthesis with synthetic avatar lip-sync.
        void Promise.all(hostedPromises).then(async results => {
          if (speechController.signal.aborted || speechRefused) return
          if (results.some(clip => clip !== null)) return
          try {
            const loaded = await profilePromise
            if (speechController.signal.aborted) return
            if (loaded) {
              personaProfileRef.current = loaded
              setPersonaProfile(loaded)
            }
            if (!muted) {
              const started = speakReply(reply, loaded?.gender ?? 'female', {
                onStart: () => {
                  setVoiceEngine('browser')
                  setSyntheticSpeaking(true)
                  setSpeaking(true)
                },
                onEnd: () => {
                  setSyntheticSpeaking(false)
                  setSpeaking(false)
                },
              })
              setVoiceMissing(!started)
            }
          } catch {
            if (!speechController.signal.aborted) setVoiceMissing(true)
          }
        })
      }
    } catch (err) {
      if (!controller.signal.aborted && chat.userId === auth.currentUser?.uid) {
        setRefusal(aiRefusal(err))
        if (text === undefined) setOpeningFailed(true)
        else setFailedSend({ text, id: messageId })
      }
    } finally {
      if (abortControllerRef.current === controller) {
        abortControllerRef.current = null
        setResponding(false)
        setIsOpening(false)
        setAwaitingFirstToken(false)
        setSearchingWeb(false)
        setStreamingReply(null)
        setPendingUser(null)
      }
    }
  }, [chat, chatId, ensurePcmQueue, hostedChatReady, interruptSpeech, muted, store, readHistory, saveMessage, conversationContext])

  useEffect(() => {
    if (chat && (chat.kind === 'text' || store) && hostedChatReady() && hasLoaded && messages.length === 0 &&
        takeFreshTextChat(chat.id, chat.userId)) {
      void runStream(undefined, 'opening')
    }
  }, [chat, hasLoaded, hostedChatReady, messages.length, runStream, store, takeFreshTextChat])

  async function handleSend(spoken?: string) {
    const text = (spoken ?? draft).trim()
    if (!text || !hasLoaded || responding || failedSend || abortControllerRef.current || !hostedChatReady()) return
    setDraft('')
    if (textareaRef.current) textareaRef.current.style.height = 'auto'

    // Both encrypted message IDs derive from this logical exchange.
    const messageId = crypto.randomUUID()
    setPendingUser({ text, id: messageId })

    // One-shot auto-title: only on the very first user message of this chat,
    // and only once per mount. Fire-and-forget — a failure here shouldn't
    // block or retry the send.
    if (!store && !hasUserMessage && !titledRef.current) {
      titledRef.current = true
      updateChatTitle(chatId, deriveChatTitle(text)).catch((err) => {
        console.warn('[chat] auto-title failed:', err)
      })
    }

    await runStream(text, messageId)
  }

  async function handleRetry() {
    if (!failedSend || !hostedChatReady()) return
    const text = failedSend.text
    const messageId = failedSend.id
    setFailedSend(null)
    await runStream(text, messageId)
  }

  function handleDiscard() {
    setRefusal(null)
    setFailedSend(null)
  }

  function handleKeyDown(e: KeyboardEvent<HTMLTextAreaElement>) {
    if (e.key === 'Enter' && !e.shiftKey) {
      e.preventDefault()
      void handleSend()
    }
  }

  function handleDraftChange(value: string) {
    setDraft(value)
    const el = textareaRef.current
    if (el) {
      el.style.height = 'auto'
      el.style.height = `${Math.min(el.scrollHeight, 160)}px`
    }
  }

  const canSend = hasLoaded && draft.trim().length > 0 && !responding && !failedSend && hostedChatReady()

  if (ownerMismatch) {
    return (
      <EmptyState
        title="This conversation couldn't be opened."
        message="We weren't able to verify this conversation belongs to you."
      />
    )
  }

  if (store && chat?.kind === 'voice') {
    return (
      <PersonaVideoCall
        title={chat.title || 'Persona call'}
        profile={personaProfile}
        videoFrame={videoFrame}
        videoTier={['original','public_domain'].includes(personaProfile?.kind ?? '') ? {...tier, toggle:()=>tier.active ? premium.current?.disable() : void premium.current?.enable(),
          available:!!chat.personaId && chat.localModelID === undefined && !tier.text.startsWith('Checking')} : undefined}
        messages={messages}
        pendingUser={pendingUser}
        streamingReply={streamingReply}
        awaitingFirstToken={awaitingFirstToken}
        searchingWeb={searchingWeb}
        responding={responding}
        isOpening={isOpening}
        openingFailed={openingFailed}
        hasLoaded={hasLoaded}
        canSend={canSend}
        draft={draft}
        onDraftChange={handleDraftChange}
        onSend={spoken => void handleSend(spoken)}
        onSkipOpening={() => abortControllerRef.current?.abort()}
        onRetryOpening={() => void runStream(undefined, 'opening')}
        failedSend={failedSend}
        onRetryFailed={() => void handleRetry()}
        onDiscardFailed={handleDiscard}
        refusal={refusal}
        voiceMissing={voiceMissing}
        speaking={speaking}
        syntheticSpeaking={syntheticSpeaking}
        voiceEngine={voiceEngine}
        muted={muted}
        onToggleMute={toggleMute}
        onInterruptSpeech={interruptSpeech}
        onUnlockAudio={unlockAudio}
        getAnalyser={getAnalyser}
        getSampleRate={getSampleRate}
        onBack={() => router.push('/chats/companions')}
        onEndCall={() => {
          abortControllerRef.current?.abort()
          interruptSpeech()
          router.push('/chats/companions')
        }}
      />
    )
  }

  return (
    <div className="flex flex-col gap-4 pb-24">
      <header className="flex items-center gap-3">
        <button
          type="button"
          onClick={() => router.push(store ? '/chats/companions' : '/chats')}
          aria-label="Back to chats"
          className="flex h-9 w-9 shrink-0 items-center justify-center rounded-full transition-opacity hover:opacity-70"
          style={{ color: 'var(--text2)' }}
        >
          <ArrowLeft size={20} strokeWidth={1.75} />
        </button>
        <h1 className="serif min-w-0 flex-1 truncate text-lg font-semibold" style={{ color: 'var(--text)' }}>
          {chat?.title || 'New chat'}
        </h1>
      </header>

      {chat?.journalId && chat?.journalTitle && (
        <div
          className="rounded-2xl px-4 py-2.5 font-sans text-xs font-medium"
          style={{ background: 'var(--accentSoft)', color: 'var(--accentDeep)' }}
        >
          Context: {chat.journalTitle}
        </div>
      )}

      <div className="flex flex-col gap-3">
        {!hasLoaded && (
          <div className="flex justify-center py-8">
            <Loader2 size={20} className="animate-spin" style={{ color: 'var(--text3)' }} />
          </div>
        )}

        {isOpening && <button type="button" onClick={() => abortControllerRef.current?.abort()}>Skip opening question</button>}
        {openingFailed && !messages.length && <button type="button" onClick={() => void runStream(undefined, 'opening')}>Retry opening question</button>}

        {messages.map((message) =>
          message.role === 'user' ? (
            <div key={message.id} className="bubble-user whitespace-pre-wrap">
              {message.text}
            </div>
          ) : (
            <AssistantBubble key={message.id} message={message} />
          ),
        )}

        {pendingUser && <div className="bubble-user whitespace-pre-wrap">{pendingUser.text}</div>}

        {refusal && <AIRefusalNotice refusal={refusal} feature="Chat" />}

        {failedSend && (
          <div
            className="flex flex-col items-end gap-2 rounded-2xl px-4 py-3"
            style={{ background: 'var(--surfaceAlt)', border: '1px solid var(--hairline)' }}
          >
            <p className="font-sans text-xs" style={{ color: 'var(--danger)' }}>
              {refusal ? 'Your message was not sent.' : <>Couldn&rsquo;t send. Please try again.</>}
            </p>
            <div className="flex gap-2">
              <button
                type="button"
                onClick={handleDiscard}
                className="font-sans text-xs font-semibold"
                style={{ color: 'var(--text2)' }}
              >
                Discard
              </button>
              <button
                type="button"
                onClick={() => void handleRetry()}
                className="font-sans text-xs font-semibold"
                style={{ color: 'var(--accent)' }}
              >
                Retry
              </button>
            </div>
          </div>
        )}

        {awaitingFirstToken && (searchingWeb
          ? <span role="status" className="font-sans text-xs opacity-75">Searching the web…</span>
          : <TypingIndicator />)}

        {!awaitingFirstToken && streamingReply !== null && (
          <div className="flex flex-col items-start">
            <div className="bubble-ai whitespace-pre-wrap text-[15px] leading-relaxed" style={{ color: 'var(--text)' }}>
              {streamingReply}
            </div>
          </div>
        )}

        <div ref={bottomRef} />
      </div>

      <div
        className="fixed inset-x-0 lg:left-[260px] bottom-0 z-40 flex justify-center px-4 pt-2"
        style={{
          paddingBottom: 'calc(1rem + env(safe-area-inset-bottom))',
          background: 'color-mix(in srgb, var(--bg) 92%, transparent)',
          backdropFilter: 'blur(14px)',
          WebkitBackdropFilter: 'blur(14px)',
          borderTop: '0.5px solid var(--hairline)',
        }}
      >
        {!store && chat?.personaId ? (
          <p>Continue this companion conversation in Argo on your iPhone.</p>
        ) : chat?.localModelID !== undefined ? (
          <p>Continue this on-device conversation in Argo on your iPhone.</p>
        ) : chatLoaded && !chat ? (
          <p>This conversation could not be opened. Reload to try again.</p>
        ) : (
          <div className="flex w-full max-w-[724px] items-end gap-2">
            <textarea
              disabled={!hostedChatReady() || !hasLoaded}
              ref={textareaRef}
              value={draft}
              onChange={(e) => handleDraftChange(e.target.value)}
              onKeyDown={handleKeyDown}
              placeholder="What's on your mind?"
              rows={1}
              className="serif min-w-0 max-h-40 flex-1 resize-none rounded-[var(--r-card)] bg-transparent px-4 py-2.5 text-base leading-relaxed focus-visible:outline-[var(--accent)] placeholder:not-italic"
              style={{ color: 'var(--text)', background: 'var(--surface)', border: '1px solid var(--hairline)' }}
            />
            <button
              type="button"
              onClick={() => void handleSend()}
              disabled={!canSend}
              aria-label="Send"
              className="flex h-11 w-11 shrink-0 items-center justify-center rounded-full text-white transition-opacity disabled:cursor-not-allowed disabled:opacity-40"
              style={{ background: 'var(--accent)', color:'var(--onAccent)' }}
            >
              <Send size={18} strokeWidth={2} />
            </button>
          </div>
        )}
      </div>
    </div>
  )
}

function TypingIndicator() {
  const dotStyle = (delay: string): CSSProperties => ({
    width: 6,
    height: 6,
    borderRadius: '50%',
    background: 'var(--text3)',
    animationDelay: delay,
  })
  return (
    <div className="flex flex-col items-start">
      <div className="bubble-ai flex items-center gap-1.5 px-4 py-3.5">
        <span className="animate-bounce" style={dotStyle('0ms')} />
        <span className="animate-bounce" style={dotStyle('150ms')} />
        <span className="animate-bounce" style={dotStyle('300ms')} />
      </div>
    </div>
  )
}

function AssistantBubble({ message }: { message: ChatMessage }) {
  const [sourcesOpen, setSourcesOpen] = useState(false)
  const sources = message.sources ?? []

  return (
    <div className="flex flex-col items-start gap-1.5">
      <div className="bubble-ai whitespace-pre-wrap text-[15px] leading-relaxed" style={{ color: 'var(--text)' }}>
        {message.text}
      </div>
      {sources.length > 0 && (
        <div className="max-w-[85%]">
          <button
            type="button"
            onClick={() => setSourcesOpen((o) => !o)}
            className="flex items-center gap-1 font-sans text-xs font-semibold transition-opacity hover:opacity-70"
            style={{ color: 'var(--accent)' }}
          >
            Sources
            <ChevronDown
              size={12}
              strokeWidth={2.25}
              style={{ transform: sourcesOpen ? 'rotate(180deg)' : undefined, transition: 'transform 0.15s' }}
            />
          </button>
          {sourcesOpen && (
            <div className="mt-1.5 flex flex-col gap-2">
              {sources.map((source, i) => (
                <Link key={i} href={`/journal/${source.journalId}`} className="card flex flex-col gap-1 p-3">
                  <p className="serif text-sm font-semibold" style={{ color: 'var(--text)' }}>
                    {source.title || 'Untitled'}
                  </p>
                  {source.snippet && (
                    <p className="line-clamp-2 font-sans text-xs" style={{ color: 'var(--text2)' }}>
                      {source.snippet}
                    </p>
                  )}
                </Link>
              ))}
            </div>
          )}
        </div>
      )}
    </div>
  )
}
