'use client'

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

export function speakReply(text: string) {
  if (!window.speechSynthesis || !window.SpeechSynthesisUtterance) return
  window.speechSynthesis.cancel()
  const line = new SpeechSynthesisUtterance(text)
  line.lang = navigator.language
  window.speechSynthesis.speak(line)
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
