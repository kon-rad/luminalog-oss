import type { Pool, PoolClient } from 'pg'
import { cleanImportedPersona, type Persona, type PersonaCredit } from './schema'
import { withSeedGallery } from './companions'

export class PersonaStoreUnavailableError extends Error {
  constructor(message = 'Persona Postgres database is not configured') {
    super(message)
    this.name = 'PersonaStoreUnavailableError'
  }
}

export type SeedablePersona = Omit<Persona, 'imagePrompt'> & { imagePrompt?: string }

interface PersonaRow {
  id: string
  name: string
  tagline: string
  description: string
  category: Persona['category']
  tags: string[]
  kind: Persona['kind']
  gender: Persona['gender']
  is_fictional: boolean
  age_gate: boolean
  system_prompt: string
  opening_line: string
  image_prompt: string
  avatar_url: string | null
  thumbnail: string | null
  images: string[]
  credits: PersonaCredit[]
  voice_id: string
  voice_provider: string
  review_required: boolean
  visible: boolean
  sort_order: number
  version: number
  chat_count?: number
  rating_count?: number
  rating_sum?: number
}

function rowToPersona(row: PersonaRow): Persona {
  const credits = Array.isArray(row.credits) && row.credits.length > 0 ? row.credits : undefined
  const persona: Persona = {
    id: row.id,
    name: row.name,
    tagline: row.tagline,
    description: row.description,
    category: row.category,
    tags: Array.isArray(row.tags) ? row.tags : [],
    kind: row.kind,
    gender: row.gender,
    isFictional: row.is_fictional,
    ageGate: row.age_gate,
    systemPrompt: row.system_prompt,
    openingLine: row.opening_line,
    imagePrompt: row.image_prompt || '',
    ...(row.avatar_url ? { avatarURL: row.avatar_url } : {}),
    ...(row.thumbnail ? { thumbnail: row.thumbnail } : {}),
    images: Array.isArray(row.images) ? row.images : [],
    ...(credits ? { credits } : {}),
    voiceId: row.voice_id,
    voiceProvider: row.voice_provider,
    reviewRequired: row.review_required,
    visible: row.visible,
    sortOrder: row.sort_order,
    version: row.version,
  }
  return withSeedGallery(cleanImportedPersona(persona))
}

export const isPersonaAvailable = (p: Persona | undefined): p is Persona =>
  !!p && p.visible === true && p.reviewRequired !== true

const CACHE_TTL_MS = 60_000
const personaCache = new Map<string, { persona: Persona | undefined; expiresAt: number }>()

export function clearPersonaCache(): void {
  personaCache.clear()
}

async function requirePool(pool?: Pool | null): Promise<Pool> {
  if (pool) return pool
  if (pool === null) throw new PersonaStoreUnavailableError()
  const { journalPool } = await import('../db/journalDb.js')
  const resolved = journalPool()
  if (!resolved) throw new PersonaStoreUnavailableError()
  return resolved
}

async function withUser<T>(pool: Pool, uid: string, fn: (client: PoolClient) => Promise<T>): Promise<T> {
  const client = await pool.connect()
  let broken = false
  try {
    await client.query('BEGIN')
    await client.query("SELECT set_config('app.uid', $1, true)", [uid])
    const result = await fn(client)
    await client.query('COMMIT')
    return result
  } catch (err) {
    await client.query('ROLLBACK').catch(() => { broken = true })
    throw err
  } finally {
    client.release(broken)
  }
}

export async function getAvailablePersonaFromDb(
  id: string,
  pool?: Pool | null,
): Promise<Persona | undefined> {
  const now = Date.now()
  if (!pool) {
    const cached = personaCache.get(id)
    if (cached && cached.expiresAt > now) return cached.persona
  }
  const db = await requirePool(pool)
  const { rows } = await db.query<PersonaRow>(
    `SELECT * FROM personas WHERE id = $1 AND visible = true AND review_required = false LIMIT 1`,
    [id],
  )
  const persona = rows[0] ? rowToPersona(rows[0]) : undefined
  if (!pool) {
    personaCache.set(id, { persona, expiresAt: now + CACHE_TTL_MS })
  }
  return persona
}

export async function listAvailablePersonasFromDb(
  uid: string,
  category?: string,
  pool?: Pool | null,
): Promise<{ personas: Persona[]; favoriteIds: Set<string> }> {
  const db = await requirePool(pool)
  return withUser(db, uid, async (client) => {
    const personasRes = category
      ? await client.query<PersonaRow>(
          `SELECT * FROM personas
           WHERE visible = true AND review_required = false AND category = $1
           ORDER BY sort_order ASC, id ASC`,
          [category],
        )
      : await client.query<PersonaRow>(
          `SELECT * FROM personas
           WHERE visible = true AND review_required = false
           ORDER BY sort_order ASC, id ASC`,
        )
    const favsRes = await client.query<{ persona_id: string }>(
      `SELECT persona_id FROM persona_favorites WHERE uid = $1`,
      [uid],
    )
    return {
      personas: personasRes.rows.map(rowToPersona),
      favoriteIds: new Set(favsRes.rows.map(r => r.persona_id)),
    }
  })
}

export async function listCompanionPersonasFromDb(
  expanded = true,
  pool?: Pool | null,
): Promise<Persona[]> {
  const db = await requirePool(pool)
  const { rows } = expanded
    ? await db.query<PersonaRow>(
        `SELECT * FROM personas
         WHERE visible = true AND review_required = false AND age_gate = false AND kind <> 'living'
         ORDER BY sort_order ASC, id ASC`,
      )
    : await db.query<PersonaRow>(
        `SELECT * FROM personas
         WHERE visible = true AND review_required = false AND age_gate = false
           AND (id LIKE 'companion-%' OR kind = 'historical')
         ORDER BY sort_order ASC, id ASC`,
      )
  return rows.map(rowToPersona)
}

export async function isPersonaFavoriteInDb(
  uid: string,
  personaId: string,
  pool?: Pool | null,
): Promise<boolean> {
  const db = await requirePool(pool)
  return withUser(db, uid, async (client) => {
    const { rows } = await client.query(
      `SELECT 1 FROM persona_favorites WHERE uid = $1 AND persona_id = $2 LIMIT 1`,
      [uid, personaId],
    )
    return rows.length > 0
  })
}

export async function setPersonaFavoriteInDb(
  uid: string,
  personaId: string,
  pool?: Pool | null,
): Promise<boolean> {
  const db = await requirePool(pool)
  return withUser(db, uid, async (client) => {
    const { rows } = await client.query(
      `SELECT 1 FROM personas WHERE id = $1 AND visible = true AND review_required = false LIMIT 1`,
      [personaId],
    )
    if (rows.length === 0) return false
    await client.query(
      `INSERT INTO persona_favorites (uid, persona_id)
       VALUES ($1, $2)
       ON CONFLICT (uid, persona_id) DO NOTHING`,
      [uid, personaId],
    )
    return true
  })
}

export async function deletePersonaFavoriteInDb(
  uid: string,
  personaId: string,
  pool?: Pool | null,
): Promise<void> {
  const db = await requirePool(pool)
  await withUser(db, uid, async (client) => {
    await client.query(
      `DELETE FROM persona_favorites WHERE uid = $1 AND persona_id = $2`,
      [uid, personaId],
    )
  })
}

export type RecordConversationOutcome = 'ok' | 'missing' | 'forbidden' | 'rated'

/**
 * Records a persona conversation and optional voice rating inside one Postgres
 * transaction. Chat ownership is checked against Postgres `vault_items` (never
 * Firestore). Idempotent on retry.
 */
export async function recordPersonaConversationInDb(
  uid: string,
  personaId: string,
  chatId: string,
  rating?: number,
  pool?: Pool | null,
): Promise<RecordConversationOutcome> {
  const db = await requirePool(pool)
  return withUser(db, uid, async (client) => {
    const personaRes = await client.query<{ id: string }>(
      `SELECT id FROM personas WHERE id = $1 AND visible = true AND review_required = false FOR UPDATE`,
      [personaId],
    )
    if (personaRes.rows.length === 0) return 'missing'

    const itemRes = await client.query<{ entry_type: string | null; flags: Record<string, unknown> | null }>(
      `SELECT entry_type, flags FROM vault_items
       WHERE uid = $1 AND item_id = $2 AND item_type = 'chat' AND NOT deleted
       LIMIT 1`,
      [uid, chatId],
    )
    const item = itemRes.rows[0]
    const itemPersonaId = typeof item?.flags?.personaId === 'string' ? item.flags.personaId : undefined
    const itemKind = item?.entry_type ?? (typeof item?.flags?.kind === 'string' ? item.flags.kind : undefined)
    if (!item || (itemPersonaId !== undefined && itemPersonaId !== personaId)) return 'forbidden'
    if (rating !== undefined && itemKind !== 'voice') return 'forbidden'

    const receiptRes = await client.query<{ persona_id: string; rating: number | null }>(
      `SELECT persona_id, rating FROM persona_conversation_stats WHERE uid = $1 AND chat_id = $2 FOR UPDATE`,
      [uid, chatId],
    )
    const receipt = receiptRes.rows[0]
    if (receipt && receipt.persona_id !== personaId) return 'forbidden'
    if (receipt && receipt.rating !== null && rating !== undefined && receipt.rating !== rating) {
      return 'rated'
    }

    const addChat = !receipt ? 1 : 0
    const addRating = rating !== undefined && (!receipt || receipt.rating === null) ? 1 : 0
    const addRatingSum = addRating ? rating! : 0

    if (!receipt) {
      await client.query(
        `INSERT INTO persona_conversation_stats (uid, chat_id, persona_id, rating)
         VALUES ($1, $2, $3, $4)`,
        [uid, chatId, personaId, rating ?? null],
      )
    } else if (addRating) {
      await client.query(
        `UPDATE persona_conversation_stats SET rating = $3 WHERE uid = $1 AND chat_id = $2`,
        [uid, chatId, rating!],
      )
    }

    if (addChat || addRating) {
      await client.query(
        `UPDATE personas
         SET chat_count = chat_count + $2,
             rating_count = rating_count + $3,
             rating_sum = rating_sum + $4,
             updated_at = now()
         WHERE id = $1`,
        [personaId, addChat, addRating, addRatingSum],
      )
    }
    return 'ok'
  })
}

/** Upserts the full persona catalog into Postgres while preserving live counters. */
export async function upsertPersonasInDb(
  personas: readonly SeedablePersona[],
  pool?: Pool | null,
): Promise<number> {
  const db = await requirePool(pool)
  const client = await db.connect()
  let broken = false
  try {
    await client.query('BEGIN')
    for (const raw of personas) {
      const normalized = withSeedGallery(cleanImportedPersona({ ...raw, imagePrompt: raw.imagePrompt ?? '' }))
      await client.query(
        `INSERT INTO personas (
           id, name, tagline, description, category, tags, kind, gender,
           is_fictional, age_gate, system_prompt, opening_line, image_prompt,
           avatar_url, thumbnail, images, credits, voice_id, voice_provider,
           review_required, visible, sort_order, version, updated_at
         ) VALUES (
           $1, $2, $3, $4, $5, $6::jsonb, $7, $8,
           $9, $10, $11, $12, $13,
           $14, $15, $16::jsonb, $17::jsonb, $18, $19,
           $20, $21, $22, $23, now()
         )
         ON CONFLICT (id) DO UPDATE SET
           name = EXCLUDED.name,
           tagline = EXCLUDED.tagline,
           description = EXCLUDED.description,
           category = EXCLUDED.category,
           tags = EXCLUDED.tags,
           kind = EXCLUDED.kind,
           gender = EXCLUDED.gender,
           is_fictional = EXCLUDED.is_fictional,
           age_gate = EXCLUDED.age_gate,
           system_prompt = EXCLUDED.system_prompt,
           opening_line = EXCLUDED.opening_line,
           image_prompt = EXCLUDED.image_prompt,
           avatar_url = EXCLUDED.avatar_url,
           thumbnail = EXCLUDED.thumbnail,
           images = EXCLUDED.images,
           credits = EXCLUDED.credits,
           voice_id = EXCLUDED.voice_id,
           voice_provider = EXCLUDED.voice_provider,
           review_required = EXCLUDED.review_required,
           visible = EXCLUDED.visible,
           sort_order = EXCLUDED.sort_order,
           version = EXCLUDED.version,
           updated_at = now()`,
        [
          normalized.id, normalized.name, normalized.tagline, normalized.description, normalized.category,
          JSON.stringify(normalized.tags), normalized.kind, normalized.gender,
          normalized.isFictional, normalized.ageGate, normalized.systemPrompt, normalized.openingLine, normalized.imagePrompt,
          normalized.avatarURL ?? null, normalized.thumbnail ?? null,
          JSON.stringify(normalized.images), JSON.stringify(normalized.credits ?? []),
          normalized.voiceId, normalized.voiceProvider,
          normalized.reviewRequired, normalized.visible, normalized.sortOrder, normalized.version,
        ],
      )
    }
    await client.query('COMMIT')
    clearPersonaCache()
    return personas.length
  } catch (err) {
    await client.query('ROLLBACK').catch(() => { broken = true })
    throw err
  } finally {
    client.release(broken)
  }
}
