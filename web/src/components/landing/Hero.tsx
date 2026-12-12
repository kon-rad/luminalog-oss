'use client'

import Image from 'next/image'
import { useEffect, useRef, useState } from 'react'
import AppStoreButton from '@/components/AppStoreButton'
import styles from './Hero.module.css'

const insight = 'You mentioned better focus after all three morning walks this week. Want to try again tomorrow?'

export default function Hero() {
  const [speech, setSpeech] = useState(false)
  const [speaking, setSpeaking] = useState(false)
  const utterance = useRef<SpeechSynthesisUtterance | null>(null)
  function listen() {
    if (utterance.current) {
      window.speechSynthesis.cancel()
      utterance.current = null
      setSpeaking(false)
      return
    }
    const voice = new SpeechSynthesisUtterance(insight)
    voice.lang = 'en-US'
    voice.onend = voice.onerror = () => {
      if (voice !== utterance.current) return
      utterance.current = null
      setSpeaking(false)
    }
    utterance.current = voice
    setSpeaking(true)
    window.speechSynthesis.speak(voice)
  }

  useEffect(() => {
    setSpeech('speechSynthesis' in window && 'SpeechSynthesisUtterance' in window)
    return () => {
      if (utterance.current) window.speechSynthesis.cancel()
    }
  }, [])

  return (
    <section className={styles.hero}>
      <div className={styles.stage}>
        <div className={styles.copy}>
          <p className={styles.label}>Argo Journal</p>
          <h1>all your scattered notes, one private place, <em>just by talking</em></h1>
          <p className={styles.intro}>Tell Argo about your day. Your voice notes, photos and writing come together in a private journal you can talk to.</p>
          <div className={styles.actions}>
            <AppStoreButton variant="white" label="Get Argo for iPhone" />
            <a href="#daily">Take a tour <span aria-hidden>↓</span></a>
          </div>
        </div>
        <div className={styles.photo}>
          <Image src="/landing/journal-portrait.webp" width={1254} height={1254} priority unoptimized alt="A woman speaking softly into her phone in warm evening light" />
          {speech && <button className={styles.listen} onClick={listen} aria-pressed={speaking}>
            <span aria-hidden>{[8,16,10,22,14,7].map(height => <i key={height} style={{height}} />)}</span>
            {speaking ? 'Stop audio' : 'Hear a sample reply'}
          </button>}
        </div>
      </div>
    </section>
  )
}
