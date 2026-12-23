import { createHash } from 'node:crypto'

async function configuredPool() {
  if (!process.env.JOURNAL_DATABASE_URL) return null
  const { journalPool } = await import('../db/journalDb.js')
  return journalPool()
}

const segmenter = new Intl.Segmenter(undefined, { granularity: 'word' })
function words(text: string) {
  let count = 0
  for (const part of segmenter.segment(text)) if (part.isWordLike) count++
  return count
}

// Call after a completed exchange. Never delay or fail a reply for analytics.
export async function recordExchange(id: unknown, uid: string, chat: string, message: string, reply: string) {
  if (typeof id !== 'string' || !message?.trim() || !reply.trim() || chat.startsWith('temporary-companion-')) return
  try {
    const pool = await configuredPool()
    if (!pool) return
    const digest = createHash('sha256').update(JSON.stringify([uid, id, chat])).digest()
    await pool.query(`INSERT INTO persona_popularity (persona_id, conversation_digest, words)
      VALUES ($1, $2, $3) ON CONFLICT (persona_id, conversation_digest)
      DO UPDATE SET words = persona_popularity.words + EXCLUDED.words`,
      [id, digest, words(message) + words(reply)])
  } catch { console.warn('[personas] popularity write unavailable') }
}

export async function popularity() {
  const pool = await configuredPool()
  if (!pool) return new Map<string, number>()
  const { rows } = await pool.query<{ persona_id: string; score: string }>(
    'SELECT persona_id, count(*) * sum(words) AS score FROM persona_popularity GROUP BY persona_id')
  return new Map(rows.map(row => [row.persona_id, Number(row.score)]))
}
