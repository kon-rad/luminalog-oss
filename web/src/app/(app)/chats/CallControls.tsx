'use client'

import { apiPost } from '@/lib/api/client'
import { resolveKokoroVoice, type KokoroVoiceId } from '@/lib/avatar/voiceSpeechClient'
import { useEffect, useRef, useState } from 'react'

interface Recognition {
  start(): void
  abort(): void
  lang: string
  onresult: (event: { results: ArrayLike<ArrayLike<{ transcript: string }>> }) => void
  onerror: () => void
  onend: () => void
}

type SpeechWindow = Window & {
  SpeechRecognition?: new () => Recognition
  webkitSpeechRecognition?: new () => Recognition
}

function recognizer() {
  const browser = window as SpeechWindow
  return browser.SpeechRecognition ?? browser.webkitSpeechRecognition
}

// Web Speech has no gender field. Only use recognized system speakers or
// explicitly labelled voices. Never let the browser silently pick its default.
const speakers = {
  male: /\b(male|Daniel|Oliver|Arthur|Alex|Fred|Aaron|Tom|Evan|Nathan|Rishi|Gordon|Lee|David|Mark|Guy|Ryan|George|James)\b/i,
  female: /\b(female|Samantha|Karen|Moira|Tessa|Victoria|Ava|Allison|Susan|Serena|Fiona|Veena|Zira|Hazel|Jenny|Aria|Sonia|Libby)\b/i,
}

type Profile = {
  id: string
  name?: string
  tagline?: string
  kind?: string
  gender?: string
  voiceId?: string
  avatarURL?: string
  thumbnail?: string
  images?: string[]
}

export interface PersonaCallProfile {
  id: string
  name: string
  tagline?: string
  kind?: string
  gender: 'male' | 'female' | null
  voiceId: KokoroVoiceId
  portraitUrl?: string
}

export async function loadPersonaProfile(id: string, signal: AbortSignal): Promise<PersonaCallProfile | null> {
  if (typeof window !== 'undefined') {
    window.speechSynthesis?.getVoices()
  }
  const lookup = new AbortController()
  const cancel = () => lookup.abort()
  signal.addEventListener('abort', cancel, { once: true })
  const timeout = window.setTimeout(cancel, 5000)
  const { people } = await apiPost<{ people: Profile[] }>('/api/personas/companions',
    { filter: 'Favorites', favorites: [id] }, lookup.signal).finally(() => {
      window.clearTimeout(timeout)
      signal.removeEventListener('abort', cancel)
    })
  const profile = people.find(person => person.id === id)
  if (!profile) return null
  const gender: 'male' | 'female' | null =
    profile.gender === 'male' || profile.gender === 'female'
      ? profile.gender
      : /^[ab]m_/.test(profile.voiceId ?? '')
        ? 'male'
        : /^[ab]f_/.test(profile.voiceId ?? '')
          ? 'female'
          : null
  return {
    id: profile.id,
    name: profile.name ?? id,
    tagline: profile.tagline,
    kind: profile.kind,
    gender,
    voiceId: resolveKokoroVoice(profile.voiceId, gender),
    portraitUrl: profile.avatarURL ?? profile.images?.[0] ?? profile.thumbnail,
  }
}

export async function loadSpeaker(id: string, signal: AbortSignal): Promise<'male' | 'female' | null> {
  const profile = await loadPersonaProfile(id, signal)
  return profile?.gender ?? null
}

export function speakReply(
  text: string,
  speaker: 'male' | 'female' | null,
  callbacks?: { onStart?: () => void; onEnd?: () => void },
) {
  if (!speaker || !window.speechSynthesis || !window.SpeechSynthesisUtterance) return false
  const language = navigator.language.toLowerCase()
  const voices = window.speechSynthesis.getVoices().filter(v => speakers[speaker].test(v.name))
  const voice = voices.find(v => v.lang.toLowerCase() === language)
    ?? voices.find(v => v.lang.split('-')[0].toLowerCase() === language.split('-')[0])
    ?? voices.find(v => /^en[-_]/i.test(v.lang))
  if (!voice) return false
  window.speechSynthesis.cancel()
  const line = new SpeechSynthesisUtterance(text)
  line.voice = voice
  line.lang = voice.lang
  if (callbacks?.onStart) line.onstart = callbacks.onStart
  if (callbacks?.onEnd) {
    line.onend = callbacks.onEnd
    line.onerror = callbacks.onEnd
  }
  window.speechSynthesis.speak(line)
  return true
}

export function CallControls({ disabled, send, end }: {
  disabled: boolean; send: (text: string) => void; end: () => void
}) {
  const current = useRef<Recognition | null>(null)
  const [listening, setListening] = useState(false)
  const [error, setError] = useState('')
  const [supported, setSupported] = useState(false)

  function stop() {
    const mic = current.current
    current.current = null
    mic?.abort()
    window.speechSynthesis?.cancel()
  }

  useEffect(() => {
    setSupported(!!recognizer() && !!window.speechSynthesis)
    return stop
  }, [])

  useEffect(() => {
    if (disabled && current.current) {
      stop()
      setListening(false)
    }
  }, [disabled])

  function talk() {
    const Engine = recognizer()
    if (!Engine || disabled) return
    stop()
    setError('')
    if (listening) {
      setListening(false)
      return
    }
    try {
      const mic = new Engine()
      current.current = mic
      mic.lang = navigator.language
      mic.onresult = event => {
        if (current.current !== mic) return
        const words = event.results[0]?.[0]?.transcript.trim()
        current.current = null
        setListening(false)
        if (words) send(words)
      }
      mic.onerror = () => {
        if (current.current === mic) setError('Couldn’t hear you. Check microphone access or type below.')
      }
      mic.onend = () => {
        if (current.current !== mic) return
        current.current = null
        setListening(false)
      }
      mic.start()
      setListening(true)
    } catch {
      current.current = null
      setError('Microphone unavailable. You can still type below.')
    }
  }

  return (
    <section className="card sticky top-2 z-10 flex flex-col gap-2 p-3 text-sm" aria-label="Voice call">
      <p>{supported ? 'Tap to speak. Your browser may process speech online. Your words are sent when you pause.' :
        'Speech unavailable in this browser. You can still type below.'}</p>
      <div className="flex flex-wrap gap-3">
        {supported && <button className="min-h-11 rounded-lg bg-[var(--accent)] px-4 text-white disabled:opacity-50"
          disabled={disabled} onClick={talk}>{listening ? 'Listening · cancel' : 'Tap to speak'}</button>}
        <button className="min-h-11" onClick={() => window.speechSynthesis?.cancel()}>Stop playback</button>
        <button className="ml-auto min-h-11 text-[var(--danger)]" onClick={() => { stop(); end() }}>End call</button>
      </div>
      {error && <p role="alert">{error}</p>}
    </section>
  )
}
