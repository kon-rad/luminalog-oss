'use client'

import { useCallback, useEffect, useMemo, useRef, useState } from 'react'
import type { KeyboardEvent } from 'react'
import {
  ArrowLeft,
  Captions,
  Loader2,
  MessageSquare,
  Mic,
  MicOff,
  PhoneOff,
  Send,
  Sparkles,
  Video,
  VideoOff,
  Volume2,
  VolumeX,
} from 'lucide-react'
import AIRefusalNotice from '@/components/app/AIRefusalNotice'
import TalkingHeadCanvas from '@/lib/avatar/TalkingHeadCanvas'
import type { AIRefusal } from '@/lib/credits/refusal'
import type { ChatMessage } from '@/lib/firestore/models'
import type { PersonaCallProfile } from './CallControls'

interface SpeechRecognitionResultItem {
  transcript: string
}

interface SpeechRecognitionResultList {
  length: number
  [index: number]: { isFinal?: boolean; [index: number]: SpeechRecognitionResultItem }
}

interface SpeechRecognitionInstance {
  start(): void
  stop(): void
  abort(): void
  lang: string
  continuous: boolean
  interimResults: boolean
  onresult: ((event: { results: SpeechRecognitionResultList }) => void) | null
  onerror: ((event: { error?: string }) => void) | null
  onend: (() => void) | null
}

type SpeechWindow = Window & {
  SpeechRecognition?: new () => SpeechRecognitionInstance
  webkitSpeechRecognition?: new () => SpeechRecognitionInstance
}

function getSpeechRecognizer() {
  if (typeof window === 'undefined') return undefined
  const w = window as SpeechWindow
  return w.SpeechRecognition ?? w.webkitSpeechRecognition
}

function formatDuration(seconds: number): string {
  const m = Math.floor(seconds / 60)
  const s = seconds % 60
  return `${String(m).padStart(2, '0')}:${String(s).padStart(2, '0')}`
}

export interface PersonaVideoCallProps {
  videoFrame?: string | null
  videoTier?: {active:boolean; text:string; toggle:()=>void; available:boolean}
  title: string
  profile: PersonaCallProfile | null
  messages: ChatMessage[]
  pendingUser: { id: string; text: string } | null
  streamingReply: string | null
  awaitingFirstToken: boolean
  searchingWeb: boolean
  responding: boolean
  isOpening: boolean
  openingFailed: boolean
  hasLoaded: boolean
  canSend: boolean
  draft: string
  onDraftChange: (value: string) => void
  onSend: (spoken?: string) => void
  onSkipOpening: () => void
  onRetryOpening: () => void
  failedSend: { id: string; text: string } | null
  onRetryFailed: () => void
  onDiscardFailed: () => void
  refusal: AIRefusal | null
  voiceMissing: boolean
  speaking: boolean
  syntheticSpeaking: boolean
  voiceEngine: 'kokoro' | 'browser'
  muted: boolean
  onToggleMute: () => void
  onInterruptSpeech: () => void
  onUnlockAudio: () => void
  getAnalyser: () => AnalyserNode | null
  getSampleRate: () => number
  onBack: () => void
  onEndCall: () => void
}

export default function PersonaVideoCall({
  videoFrame, videoTier,
  title,
  profile,
  messages,
  pendingUser,
  streamingReply,
  awaitingFirstToken,
  searchingWeb,
  responding,
  isOpening,
  openingFailed,
  hasLoaded,
  canSend,
  draft,
  onDraftChange,
  onSend,
  onSkipOpening,
  onRetryOpening,
  failedSend,
  onRetryFailed,
  onDiscardFailed,
  refusal,
  voiceMissing,
  speaking,
  syntheticSpeaking,
  voiceEngine,
  muted,
  onToggleMute,
  onInterruptSpeech,
  onUnlockAudio,
  getAnalyser,
  getSampleRate,
  onBack,
  onEndCall,
}: PersonaVideoCallProps) {
  const [speechSupported, setSpeechSupported] = useState(false)
  const [listening, setListening] = useState(false)
  const [handsFree, setHandsFree] = useState(false)
  const [interimTranscript, setInterimTranscript] = useState('')
  const [micError, setMicError] = useState('')
  const [showCaptions, setShowCaptions] = useState(true)
  const [showTranscript, setShowTranscript] = useState(false)
  const [cameraOn, setCameraOn] = useState(false)
  const [cameraError, setCameraError] = useState('')
  const [rigStatus, setRigStatus] = useState<'loading' | 'rigged' | 'ambient'>('loading')
  const [elapsedSec, setElapsedSec] = useState(0)

  const recognitionRef = useRef<SpeechRecognitionInstance | null>(null)
  const cameraStreamRef = useRef<MediaStream | null>(null)
  const selfVideoRef = useRef<HTMLVideoElement | null>(null)
  const transcriptEndRef = useRef<HTMLDivElement | null>(null)
  const wasBusyRef = useRef(false)
  const sendRef = useRef(onSend)
  sendRef.current = onSend

  const inputDisabled = responding || !hasLoaded || !!failedSend

  useEffect(() => {
    setSpeechSupported(!!getSpeechRecognizer())
  }, [])

  // Call duration timer.
  useEffect(() => {
    const id = window.setInterval(() => setElapsedSec(s => s + 1), 1000)
    return () => window.clearInterval(id)
  }, [])

  // Keep transcript drawer scrolled to newest turn when open.
  useEffect(() => {
    if (showTranscript) {
      transcriptEndRef.current?.scrollIntoView?.({ behavior: 'smooth', block: 'end' })
    }
  }, [showTranscript, messages, pendingUser, streamingReply])

  const stopListening = useCallback(() => {
    const rec = recognitionRef.current
    recognitionRef.current = null
    if (rec) {
      rec.onresult = null
      rec.onerror = null
      rec.onend = null
      try {
        rec.abort()
      } catch {
        // Ignore already stopped recognizer.
      }
    }
    setListening(false)
    setInterimTranscript('')
  }, [])

  const startListening = useCallback(() => {
    const Engine = getSpeechRecognizer()
    if (!Engine || inputDisabled) return
    onUnlockAudio()
    onInterruptSpeech()
    stopListening()
    setMicError('')
    try {
      const rec = new Engine()
      recognitionRef.current = rec
      rec.lang = navigator.language || 'en-US'
      rec.continuous = false
      rec.interimResults = true

      rec.onresult = event => {
        if (recognitionRef.current !== rec) return
        let interim = ''
        let finalText = ''
        for (let i = 0; i < event.results.length; i++) {
          const item = event.results[i]
          const text = item?.[0]?.transcript ?? ''
          if (item?.isFinal) finalText += text
          else interim += text
        }
        setInterimTranscript((finalText + interim).trim())
        const cleanFinal = finalText.trim()
        if (cleanFinal) {
          recognitionRef.current = null
          setListening(false)
          setInterimTranscript('')
          sendRef.current(cleanFinal)
        }
      }

      rec.onerror = event => {
        if (recognitionRef.current !== rec) return
        recognitionRef.current = null
        setListening(false)
        setInterimTranscript('')
        if (event.error !== 'aborted' && event.error !== 'no-speech') {
          setHandsFree(false)
          setMicError('Could not access microphone. Check browser permissions or type in the transcript.')
        }
      }

      rec.onend = () => {
        if (recognitionRef.current !== rec) return
        recognitionRef.current = null
        setListening(false)
        setInterimTranscript('')
      }

      rec.start()
      setListening(true)
    } catch {
      recognitionRef.current = null
      setListening(false)
      setHandsFree(false)
      setMicError('Microphone unavailable in this browser. Open the transcript drawer to type.')
    }
  }, [inputDisabled, onInterruptSpeech, onUnlockAudio, stopListening])

  // Streaming can outlast playback. Wait until both have finished.
  const busy = speaking || responding || !hasLoaded
  useEffect(() => {
    const becameIdle = wasBusyRef.current && !busy
    wasBusyRef.current = busy
    if (!handsFree || !becameIdle || inputDisabled || !speechSupported || listening) return
    const timer = window.setTimeout(() => {
      if (!recognitionRef.current) startListening()
    }, 450)
    return () => window.clearTimeout(timer)
  }, [handsFree, busy, inputDisabled, speechSupported, listening, startListening])

  // Stop local camera tracks cleanly.
  const stopCamera = useCallback(() => {
    const stream = cameraStreamRef.current
    cameraStreamRef.current = null
    if (stream) {
      for (const track of stream.getTracks()) track.stop()
    }
    if (selfVideoRef.current) selfVideoRef.current.srcObject = null
    setCameraOn(false)
  }, [])

  const toggleCamera = useCallback(async () => {
    setCameraError('')
    if (cameraOn) {
      stopCamera()
      return
    }
    if (typeof navigator === 'undefined' || !navigator.mediaDevices?.getUserMedia) {
      setCameraError('Camera preview is unavailable in this browser.')
      return
    }
    try {
      const stream = await navigator.mediaDevices.getUserMedia({
        video: { facingMode: 'user', width: { ideal: 480 }, height: { ideal: 640 } },
        audio: false,
      })
      cameraStreamRef.current = stream
      setCameraOn(true)
    } catch {
      setCameraError('Camera access was declined or unavailable.')
    }
  }, [cameraOn, stopCamera])

  useEffect(() => {
    if (cameraOn && selfVideoRef.current && cameraStreamRef.current) {
      selfVideoRef.current.srcObject = cameraStreamRef.current
    }
  }, [cameraOn])

  // Clean up mic and camera on unmount.
  useEffect(() => {
    return () => {
      stopListening()
      stopCamera()
    }
  }, [stopCamera, stopListening])

  const callState: 'idle' | 'listening' | 'thinking' | 'speaking' = useMemo(() => {
    if (speaking) return 'speaking'
    if (listening) return 'listening'
    if (responding || awaitingFirstToken) return 'thinking'
    return 'idle'
  }, [awaitingFirstToken, listening, responding, speaking])

  const statusLabel = useMemo(() => {
    if (!hasLoaded) return 'Connecting...'
    if (searchingWeb) return 'Searching the web...'
    if (speaking) return 'Speaking'
    if (listening) return 'Listening'
    if (responding || awaitingFirstToken) return 'Thinking...'
    return 'Ready'
  }, [awaitingFirstToken, hasLoaded, listening, responding, searchingWeb, speaking])

  // Live caption text shows user interim words, active streaming reply, or latest assistant turn.
  const latestCaption = useMemo(() => {
    if (interimTranscript) return { role: 'user' as const, text: interimTranscript }
    if (streamingReply) return { role: 'assistant' as const, text: streamingReply }
    for (let i = messages.length - 1; i >= 0; i--) {
      if (messages[i].role === 'assistant' && messages[i].text.trim()) {
        return { role: 'assistant' as const, text: messages[i].text }
      }
    }
    return null
  }, [interimTranscript, messages, streamingReply])

  function handleKeyDown(e: KeyboardEvent<HTMLTextAreaElement>) {
    if (e.key === 'Enter' && !e.shiftKey) {
      e.preventDefault()
      onUnlockAudio()
      onSend()
    }
  }

  function handleEnd() {
    stopListening()
    stopCamera()
    onInterruptSpeech()
    onEndCall()
  }

  const personaName = profile?.name || title || 'Persona'

  return (
    <div className="flex flex-col gap-3 pb-6">
      {/* Header bar */}
      <header className="flex items-center gap-3">
        <button
          type="button"
          onClick={() => {
            stopListening()
            stopCamera()
            onInterruptSpeech()
            onBack()
          }}
          aria-label="Back to companions"
          className="flex h-11 w-11 shrink-0 items-center justify-center rounded-md border border-[var(--hairline)] transition-opacity hover:opacity-80"
          style={{ color: 'var(--text)', background: 'var(--surface)' }}
        >
          <ArrowLeft size={18} strokeWidth={1.75} />
        </button>

        <div className="min-w-0 flex-1">
          <div className="flex items-center gap-2">
            <h1 className="serif truncate text-xl font-semibold" style={{ color: 'var(--text)' }}>
              {personaName}
            </h1>
            <span
              role="status"
              className="inline-flex items-center gap-1.5 rounded-md px-2 py-0.5 font-sans text-[11px] font-semibold"
              style={{
                background:
                  callState === 'speaking'
                    ? 'var(--accentSoft)'
                    : callState === 'listening'
                      ? 'rgba(16, 185, 129, 0.14)'
                      : 'var(--surfaceAlt)',
                color:
                  callState === 'speaking'
                    ? 'var(--accentDeep)'
                    : callState === 'listening'
                      ? '#047857'
                      : 'var(--text2)',
              }}
            >
              <span
                className={`h-1.5 w-1.5 rounded-full ${callState === 'speaking' || callState === 'listening' ? 'animate-pulse' : ''}`}
                style={{
                  background:
                    callState === 'speaking'
                      ? 'var(--accent)'
                      : callState === 'listening'
                        ? '#10B981'
                        : 'var(--text3)',
                }}
              />
              {statusLabel}
            </span>
          </div>
          {profile?.tagline && (
            <p className="truncate font-sans text-xs" style={{ color: 'var(--text2)' }}>
              {profile.tagline}
            </p>
          )}
        </div>

        <div className="flex shrink-0 flex-col items-end font-mono text-xs" style={{ color: 'var(--text2)' }}>
          <span aria-label="Call duration">{formatDuration(elapsedSec)}</span>
          <span className="font-sans text-[11px]" style={{ color: 'var(--text3)' }}>
            {voiceEngine === 'kokoro' ? 'Kokoro voice' : 'Browser voice'} · AI usage tracked
          </span>
        </div>
      </header>

      {videoTier && <div className="flex flex-wrap items-center gap-3 text-sm">
        <span className="font-medium">{videoTier.active ? 'Premium video' : 'Standard · local animation'}</span>
        <button type="button" disabled={!videoTier.available} onClick={videoTier.toggle}
          className="min-h-11 rounded-md border border-[var(--hairline)] px-4 font-medium disabled:opacity-50">
          {videoTier.active ? 'Switch to Standard' : 'Check Premium price'}
        </button>
        <span role="status">{videoTier.text}</span>
      </div>}
      {/* Main video call stage + optional side transcript */}
      <div className={`grid gap-3 ${showTranscript ? 'lg:grid-cols-[minmax(0,1fr)_340px]' : 'grid-cols-1'}`}>
        <section
          aria-label="Persona video call stage"
          className="relative flex min-h-[420px] flex-col overflow-hidden rounded-lg border border-[var(--hairline)] sm:min-h-[500px]"
          style={{ background: '#16130E' }}
        >
          {/* Top-left subtle rig capability pill */}
          <div className="pointer-events-none absolute left-3 top-3 z-20 flex flex-wrap items-center gap-2">
            <span className="inline-flex items-center gap-1 rounded-md bg-black/55 px-2.5 py-1 font-sans text-[11px] font-medium text-[#F4F0E9] backdrop-blur-sm">
              <Sparkles size={12} className="text-[#F2CB4C]" />
              {rigStatus === 'rigged'
                ? 'Live face mesh'
                : rigStatus === 'loading'
                  ? 'Preparing avatar'
                  : 'Portrait presence'}
            </span>
          </div>

          {/* Animated talking-head portrait canvas */}
          <div className="relative h-[420px] w-full sm:h-[500px]">
            <TalkingHeadCanvas
              personaName={personaName}
              portraitUrl={profile?.portraitUrl}
              callState={callState}
              getAnalyser={getAnalyser}
              getSampleRate={getSampleRate}
              syntheticSpeaking={syntheticSpeaking}
              onRigStatusChange={setRigStatus}
            />

            {videoFrame && <img alt="" className="absolute inset-0 h-full w-full bg-black object-contain"
              src={'data:image/jpeg;base64,'+videoFrame} />}
            {/* Optional local-only self-view camera PiP */}
            {cameraOn && (
              <div className="absolute bottom-20 right-3 z-20 h-32 w-24 overflow-hidden rounded-lg border border-white/25 bg-black shadow-lg sm:h-40 sm:w-28">
                <video
                  ref={selfVideoRef}
                  autoPlay
                  playsInline
                  muted
                  aria-label="Your local camera preview"
                  className="h-full w-full -scale-x-100 object-cover"
                />
                <span className="absolute bottom-1 left-1 rounded bg-black/65 px-1.5 py-0.5 font-sans text-[10px] text-white/90">
                  Local only
                </span>
              </div>
            )}

            {/* Live captions overlay */}
            {showCaptions && (latestCaption || awaitingFirstToken || !hasLoaded) && (
              <div className="pointer-events-none absolute inset-x-3 bottom-3 z-20 flex justify-center">
                <div className="max-w-[92%] rounded-lg bg-black/72 px-3.5 py-2 text-center backdrop-blur-sm">
                  {!hasLoaded ? (
                    <span className="inline-flex items-center gap-2 font-sans text-xs text-[#E7E0D5]">
                      <Loader2 size={14} className="animate-spin text-[#F2CB4C]" />
                      Loading conversation...
                    </span>
                  ) : awaitingFirstToken ? (
                    <span className="inline-flex items-center gap-2 font-sans text-xs text-[#E7E0D5]">
                      <Loader2 size={14} className="animate-spin text-[#F2CB4C]" />
                      {searchingWeb ? 'Searching the web...' : `${personaName} is thinking...`}
                    </span>
                  ) : latestCaption ? (
                    <p className="line-clamp-3 font-sans text-sm leading-snug text-[#F8F5F0]">
                      <span className="mr-1.5 text-xs font-semibold text-[#F2CB4C]">
                        {latestCaption.role === 'user' ? 'You:' : `${personaName}:`}
                      </span>
                      {latestCaption.text}
                    </p>
                  ) : null}
                </div>
              </div>
            )}
          </div>

          {/* Call controls dock */}
          <div className="flex flex-wrap items-center justify-center gap-2 border-t border-white/10 bg-[#1B1712] px-3 py-3">
            {speechSupported && (
              <button
                type="button"
                disabled={inputDisabled && !listening}
                onClick={() => {
                  if (listening) stopListening()
                  else startListening()
                }}
                className="flex min-h-11 items-center gap-2 rounded-md px-4 font-sans text-sm font-semibold text-white transition-opacity disabled:opacity-45"
                style={{
                  background: listening ? '#059669' : 'var(--accent)',
                }}
              >
                {listening ? <MicOff size={17} /> : <Mic size={17} />}
                {listening ? 'Stop listening' : speaking ? 'Interrupt & speak' : 'Tap to speak'}
              </button>
            )}

            {speechSupported && (
              <button
                type="button"
                aria-pressed={handsFree}
                disabled={!handsFree && !!failedSend}
                onClick={() => {
                  if (handsFree) {
                    setHandsFree(false)
                    stopListening()
                    return
                  }
                  setHandsFree(true)
                  if (!busy && !recognitionRef.current) startListening()
                  else onUnlockAudio()
                }}
                className="min-h-11 rounded-md border px-3 font-sans text-xs font-medium transition-colors"
                style={{
                  borderColor: handsFree ? '#F2CB4C' : 'rgba(255,255,255,0.18)',
                  background: handsFree ? 'rgba(242, 203, 76, 0.16)' : 'rgba(255,255,255,0.06)',
                  color: handsFree ? '#F2CB4C' : '#E7E0D5',
                }}
              >
                Hands-free {handsFree ? 'on' : 'off'}
              </button>
            )}

            <button
              type="button"
              onClick={() => void toggleCamera()}
              aria-pressed={cameraOn}
              aria-label={cameraOn ? 'Turn off local camera preview' : 'Turn on local camera preview'}
              className="flex h-11 w-11 items-center justify-center rounded-md border border-white/15 bg-white/5 text-[#F4F0E9] transition-colors hover:bg-white/10"
            >
              {cameraOn ? <Video size={18} className="text-[#F2CB4C]" /> : <VideoOff size={18} />}
            </button>

            <button
              type="button"
              onClick={() => {
                onUnlockAudio()
                onToggleMute()
              }}
              aria-pressed={muted}
              aria-label={muted ? 'Unmute persona voice' : 'Mute persona voice'}
              className="flex h-11 w-11 items-center justify-center rounded-md border border-white/15 bg-white/5 text-[#F4F0E9] transition-colors hover:bg-white/10"
            >
              {muted ? <VolumeX size={18} className="text-[#F87171]" /> : <Volume2 size={18} />}
            </button>

            <button
              type="button"
              onClick={() => setShowCaptions(v => !v)}
              aria-pressed={showCaptions}
              aria-label={showCaptions ? 'Hide captions' : 'Show captions'}
              className="flex h-11 w-11 items-center justify-center rounded-md border border-white/15 bg-white/5 text-[#F4F0E9] transition-colors hover:bg-white/10"
            >
              <Captions size={18} className={showCaptions ? 'text-[#F2CB4C]' : undefined} />
            </button>

            <button
              type="button"
              onClick={() => setShowTranscript(v => !v)}
              aria-pressed={showTranscript}
              aria-label={showTranscript ? 'Hide transcript and keyboard' : 'Show transcript and keyboard'}
              className="flex min-h-11 items-center gap-1.5 rounded-md border border-white/15 bg-white/5 px-3 font-sans text-xs font-medium text-[#F4F0E9] transition-colors hover:bg-white/10"
            >
              <MessageSquare size={16} className={showTranscript ? 'text-[#F2CB4C]' : undefined} />
              <span>Transcript</span>
            </button>

            <button
              type="button"
              onClick={handleEnd}
              aria-label="End call"
              className="ml-auto flex min-h-11 items-center gap-1.5 rounded-md bg-[#B91C1C] px-3.5 font-sans text-sm font-semibold text-white transition-opacity hover:opacity-90"
            >
              <PhoneOff size={16} />
              <span>End</span>
            </button>
          </div>
        </section>

        {/* Collapsible transcript & keyboard panel */}
        {showTranscript && (
          <aside
            aria-label="Call transcript"
            className="card flex max-h-[560px] flex-col overflow-hidden p-3"
          >
            <div className="mb-2 flex items-center justify-between border-b border-[var(--hairline)] pb-2">
              <h2 className="serif text-base font-semibold" style={{ color: 'var(--text)' }}>
                Transcript
              </h2>
              <span className="font-sans text-xs" style={{ color: 'var(--text3)' }}>
                Encrypted in vault
              </span>
            </div>

            <div className="flex flex-1 flex-col gap-2.5 overflow-y-auto pr-1">
              {!hasLoaded && (
                <div className="flex justify-center py-6">
                  <Loader2 size={18} className="animate-spin" style={{ color: 'var(--text3)' }} />
                </div>
              )}

              {messages.map(m => (
                <div
                  key={m.id}
                  className={m.role === 'user' ? 'bubble-user whitespace-pre-wrap text-sm' : 'bubble-ai whitespace-pre-wrap text-sm'}
                >
                  {m.text}
                </div>
              ))}

              {pendingUser && <div className="bubble-user whitespace-pre-wrap text-sm">{pendingUser.text}</div>}
              {!awaitingFirstToken && streamingReply && (
                <div className="bubble-ai whitespace-pre-wrap text-sm">{streamingReply}</div>
              )}
              <div ref={transcriptEndRef} />
            </div>

            <div className="mt-2 flex items-end gap-2 border-t border-[var(--hairline)] pt-2">
              <textarea
                disabled={!hasLoaded || responding || !!failedSend}
                value={draft}
                onChange={e => onDraftChange(e.target.value)}
                onKeyDown={handleKeyDown}
                placeholder={`Type to ${personaName}...`}
                rows={1}
                className="serif max-h-28 flex-1 resize-none rounded-md px-3 py-2 text-sm outline-none"
                style={{
                  color: 'var(--text)',
                  background: 'var(--bg)',
                  border: '1px solid var(--hairline)',
                }}
              />
              <button
                type="button"
                disabled={!canSend}
                onClick={() => {
                  onUnlockAudio()
                  onSend()
                }}
                aria-label="Send message"
                className="flex h-11 w-11 shrink-0 items-center justify-center rounded-md text-white transition-opacity disabled:opacity-40"
                style={{ background: 'var(--accent)' }}
              >
                <Send size={16} />
              </button>
            </div>
          </aside>
        )}
      </div>

      {/* Inline notices, errors, opening controls, and credit refusals */}
      <div className="flex flex-col gap-2">
        {isOpening && (
          <div className="flex items-center justify-between rounded-md border border-[var(--hairline)] px-3 py-2 text-xs" style={{ background: 'var(--surface)' }}>
            <span style={{ color: 'var(--text2)' }}>Preparing {personaName}&rsquo;s greeting...</span>
            <button type="button" className="font-semibold underline" style={{ color: 'var(--accent)' }} onClick={onSkipOpening}>
              Skip opening
            </button>
          </div>
        )}

        {openingFailed && !messages.length && (
          <div className="flex items-center justify-between rounded-md border border-[var(--hairline)] px-3 py-2 text-xs" style={{ background: 'var(--surface)' }}>
            <span style={{ color: 'var(--text2)' }}>Could not load the opening greeting.</span>
            <button type="button" className="font-semibold underline" style={{ color: 'var(--accent)' }} onClick={onRetryOpening}>
              Retry opening
            </button>
          </div>
        )}

        {refusal && <AIRefusalNotice refusal={refusal} feature="Companion voice call" />}

        {failedSend && (
          <div
            className="flex items-center justify-between gap-3 rounded-md border border-[var(--hairline)] px-3 py-2 text-xs"
            style={{ background: 'var(--surfaceAlt)' }}
          >
            <span style={{ color: 'var(--danger)' }}>
              {refusal ? 'Your turn was not sent.' : 'Could not send your turn. Please try again.'}
            </span>
            <div className="flex gap-3">
              <button type="button" onClick={onDiscardFailed} className="font-semibold" style={{ color: 'var(--text2)' }}>
                Discard
              </button>
              <button type="button" onClick={onRetryFailed} className="font-semibold" style={{ color: 'var(--accent)' }}>
                Retry
              </button>
            </div>
          </div>
        )}

        {voiceMissing && (
          <p role="status" className="font-sans text-xs" style={{ color: 'var(--text2)' }}>
            Voice playback is unavailable right now. Captions and transcript remain active.
          </p>
        )}

        {!speechSupported && (
          <p className="font-sans text-xs" style={{ color: 'var(--text2)' }}>
            Browser speech recognition is unavailable here. Open Transcript to type while hearing and watching {personaName} reply.
          </p>
        )}

        {micError && (
          <p role="alert" className="font-sans text-xs" style={{ color: 'var(--danger)' }}>
            {micError}
          </p>
        )}

        {cameraError && (
          <p role="alert" className="font-sans text-xs" style={{ color: 'var(--danger)' }}>
            {cameraError}
          </p>
        )}

        <p className="font-sans text-[11px]" style={{ color: 'var(--text3)' }}>
          Standard animation and optional camera preview stay local. Premium uses a remote renderer for AI speech and portrait. Spoken replies use Argo&rsquo;s open-source Kokoro voice and count toward your account AI usage.
        </p>
      </div>
    </div>
  )
}
