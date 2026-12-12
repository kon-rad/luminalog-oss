'use client'

import { useEffect, useRef, useState } from 'react'
import AppStoreButton from '@/components/AppStoreButton'
import styles from './Hero.module.css'

const insight = 'You mentioned better focus after all three morning walks this week. Want to try again tomorrow?'

const steps = [
  ['Start with one prompt', 'What gave you energy today? Say it out loud or type a few lines. Keep voice notes, photos and handwriting together in one journal.'],
  ['Talk it through', 'Use private, uncensored voice and text chat to ask what keeps coming up. Argo can connect today’s entry to something you wrote weeks ago.'],
  ['Come back tomorrow', 'Build a daily streak. Turn a reflection you choose into a card to share on social media. Keep the rest of the entry to yourself.'],
]

export default function Hero() {
  const canvas = useRef<HTMLCanvasElement>(null)
  const [paused, setPaused] = useState(true)
  const [ready, setReady] = useState(false)
  const [reply, setReply] = useState(false)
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

  const play = useRef<((active: boolean) => void) | undefined>(undefined)

  useEffect(() => {
    setSpeech('speechSynthesis' in window && 'SpeechSynthesisUtterance' in window)
    const element = canvas.current!
    const motion = matchMedia('(prefers-reduced-motion: reduce)')
    const preference = () => setPaused(motion.matches)
    preference()
    motion.addEventListener('change', preference)
    let disposed = false
    let cleanup: (() => void) | undefined
    const observer = new IntersectionObserver(([entry]) => {
      if (!entry.isIntersecting) return
      observer.disconnect()
      import('./journalScene').then(({ createScene }) => {
        if (disposed) return
        const scene = createScene(element, setReply)
        play.current = scene.play
        cleanup = scene.dispose
        setReady(true)
      }).catch(() => setReady(false))
    })
    observer.observe(element.parentElement!)
    return () => {
      disposed = true
      if (utterance.current) window.speechSynthesis.cancel()
      observer.disconnect()
      motion.removeEventListener('change', preference)
      cleanup?.()
    }
  }, [])

  useEffect(() => { if (ready) play.current?.(!paused) }, [ready, paused])

  return (
    <section className={styles.hero}>
      <div className={styles.grid}>
        <div>
          <p className={styles.label}>Argo Journal</p>
          <h1 className="serif">all your scattered notes, one private place, <em>just by talking</em></h1>
          <p className={styles.intro}>Tell Argo about your day. Ask a question and hear what your journal reveals over time.</p>
          <div className={styles.actions}>
            <AppStoreButton />
            <a href="#daily">See the daily habit ↓</a>
          </div>
        </div>
        <figure className={styles.demo}>
          <canvas ref={canvas} hidden={!ready} aria-label="A person speaks into a phone. A floating map links three journal entries and sends a pattern back." />
          <figcaption>
            <div className={styles.controls}>
              <span>Illustrated example</span>
              {speech && <button onClick={listen}>{speaking ? 'Stop audio' : 'Hear Argo'}</button>}
              {ready && <button onClick={() => setPaused(!paused)}>{paused ? 'Play' : 'Pause'} animation</button>}
            </div>
            <p data-active={!reply && !speaking}>You　“I walked before work. I could finally focus.”</p>
            <p data-active={reply || paused || speaking}>Argo　“{insight}”</p>
          </figcaption>
        </figure>
      </div>
      <div id="daily" className={styles.daily}>
        <h2 className="serif">A few minutes every day</h2>
        <div className={styles.steps}>
          {steps.map(([title, text], index) => <div key={title}>
            <span className={styles.label}>0{index + 1}</span>
            <h3 className="serif">{title}</h3>
            <p>{text}</p>
          </div>)}
        </div>
        <a href="#voice-and-life-story">Coming to iPhone · Explore the Life Story Interview ↓</a>
      </div>
    </section>
  )
}
