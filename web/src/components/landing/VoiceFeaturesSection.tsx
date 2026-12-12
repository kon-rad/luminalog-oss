import styles from './Hero.module.css'

const chapters = ['Life chapters', 'Bright memories', 'Harder moments', 'What comes next', 'Challenges', 'What you believe', 'The theme']

export default function VoiceFeaturesSection() {
  return (
    <section id="voice-and-life-story" className={styles.story}>
      <div className="wrap">
        <p className={styles.label}>Coming in the next iPhone update</p>
        <h2>Your voice. Your life story.</h2>
        <div className={styles.features}>
          <article>
            <h3>Talk at your own pace</h3>
            <p>Speak freely and interrupt Argo whenever a new thought comes to you. Your iPhone handles speech and transcription. Call audio stays on your phone.</p>
            <details>
              <summary>How voice calls work</summary>
              <p>Speech models download on your first call. Argo encrypts stored transcripts. For a reply, your words and selected journal context travel as text to our server and AI provider over the internet.</p>
              <a href="/articles/consumer-ai">Explore consumer AI ↗</a>
            </details>
          </article>
          <article>
            <h3>Life Story Interview</h3>
            <p>Tell your story in seven chapters. Skip any question, pick up where you left off and keep the transcript of each conversation.</p>
            <details>
              <summary>Explore the seven chapters</summary>
              <ol>{chapters.map(chapter => <li key={chapter}>{chapter}</li>)}</ol>
              <p>The interviewer receives your spoken answers as text and works without your journal history. This interview is for reflection only.</p>
            </details>
          </article>
        </div>
      </div>
    </section>
  )
}
