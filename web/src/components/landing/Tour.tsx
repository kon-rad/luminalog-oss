'use client'

import { useEffect, useRef, useState } from 'react'
import Image from 'next/image'
import styles from './Hero.module.css'

const screens = [
  ['home.png', 'Start with a prompt', 'What gave you energy today? Answer one question each day to build your streak.', 'Daily journal home with a streak counter'],
  ['record.png', 'Say it while it’s fresh', 'Tap record and tell the story in your own words. Add a photo or type a thought whenever you like.', 'Voice recording in a new journal entry'],
  ['journal.png', 'Find it all in one place', 'Come back to a voice note, a handwritten page or a photo in the same timeline.', 'Journal timeline with entries arranged by date'],
  ['entry.png', 'Ask about a pattern', 'Try asking “When do I focus best?” in private, uncensored voice or text chat. See what connects your entries.', 'Journal entry with highlights and a chat button'],
  ['insight-card.png', 'Share just one thought', 'Turn a reflection into a social media card. Choose what to share and keep the full entry private.', 'An illustrated reflection card in the share sheet'],
  ['constellation.png', 'Watch your habit grow', 'Each day you journal adds a star. Come back tomorrow and pick up where you left off.', 'A constellation of journaling days'],
]

export default function Tour() {
  const rail = useRef<HTMLDivElement>(null)
  const [index, setIndex] = useState(0)
  function select(i: number) {
    const el = rail.current!
    const slide = el.children[i] as HTMLElement | undefined
    if (slide) el.scrollTo({ left: slide.offsetLeft - (el.clientWidth - slide.offsetWidth) / 2 })
  }
  useEffect(() => {
    function followLink() {
      const target = ['#journaling', '#reflect', '#practice'].indexOf(location.hash)
      if (target >= 0) {
        document.getElementById('daily')?.scrollIntoView()
        select([0, 4, 5][target])
      }
    }
    followLink()
    window.addEventListener('hashchange', followLink)
    return () => window.removeEventListener('hashchange', followLink)
  }, [])
  return (
    <section id="daily" aria-label="Journal screenshot tour" className={styles.tour}>
      <div className={'wrap ' + styles.heading}>
        <div>
          <p className={styles.label}>Inside Argo</p>
          <h2>A few minutes every day</h2>
        </div>
        <div className={styles.arrows}>
          <button aria-label="Previous screenshot" disabled={!index} onClick={() => select(index - 1)}>←</button>
          <button aria-label="Next screenshot" disabled={index === screens.length - 1} onClick={() => select(index + 1)}>→</button>
        </div>
      </div>
      <div className={styles.rail} ref={rail} tabIndex={0} role="group" aria-label="Screenshots. Use left and right arrow keys."
        onKeyDown={event => {
          if (event.key !== 'ArrowLeft' && event.key !== 'ArrowRight') return
          event.preventDefault()
          select(index + (event.key === 'ArrowLeft' ? -1 : 1))
        }}
        onScroll={event => {
          const el = event.currentTarget
          const stride = (el.children[1] as HTMLElement).offsetLeft - (el.children[0] as HTMLElement).offsetLeft
          setIndex(Math.max(0, Math.min(screens.length - 1, Math.round(el.scrollLeft / stride))))
        }}>
        {screens.map(([file, title, text, alt], i) => (
          <article key={file} className={styles.slide} data-active={index === i}>
            <div>
              <span className={styles.label}>0{i + 1} / 0{screens.length}</span>
              <h3>{title}</h3>
              <p>{text}</p>
            </div>
            <Image unoptimized src={'/demo-day/shot-' + file} width={234} height={506} alt={alt} />
          </article>
        ))}
      </div>
      <div className={styles.dots}>
        {screens.map(([, title], i) => <button key={title} aria-label={title} aria-current={index === i} onClick={() => select(i)} />)}
      </div>
    </section>
  )
}
