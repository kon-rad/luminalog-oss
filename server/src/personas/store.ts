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
  backstory: string[]
  category: Persona['category']
  tags: string[]
  kind: Persona['kind']
  gender: NonNullable<Persona['gender']>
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
}

function rowToPersona(row: PersonaRow): Persona {
  const credits = Array.isArray(row.credits) && row.credits.length > 0 ? row.credits : undefined
  const persona: Persona = {
    id: row.id,
    name: row.name,
    tagline: row.tagline,
    description: row.description,
    ...(Array.isArray(row.backstory) && row.backstory.length > 0 ? { backstory: row.backstory } : {}),
    category: row.category,
    tags: Array.isArray(row.tags) ? row.tags : [],
    kind: row.kind,
    gender: row.gender,
    isFictional: row.is_fictional,
    ageGate: row.age_gate,
    systemPrompt: row.system_prompt,
    openingLine: row.opening_line,
    ...(row.image_prompt ? { imagePrompt: row.image_prompt } : {}),
    ...(row.avatar_url ? { avatarURL: row.avatar_url } : {}),
    ...(row.thumbnail ? { thumbnail: row.thumbnail } : {}),
    images: Array.isArray(row.images) ? row.images : [],
    ...(credits ? { credits } : {}),
    // Older catalogs can still contain the retired local-only speaker.
    voiceId: row.voice_provider === 'kokoro' && row.voice_id === 'bf_isabella' ? 'bf_emma' : row.voice_id,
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
let companionsCache: { personas: Persona[]; expiresAt: number } | undefined

export function clearPersonaCache(): void {
  personaCache.clear()
  companionsCache = undefined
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
  pool?: Pool | null,
): Promise<Persona[]> {
  const now = Date.now()
  if (!pool && companionsCache && companionsCache.expiresAt > now) {
    return companionsCache.personas
  }
  const db = await requirePool(pool)
  const { rows } = await db.query<PersonaRow>(
    `SELECT * FROM personas
     WHERE visible = true AND review_required = false AND age_gate = false
     ORDER BY sort_order ASC, id ASC`,
  )
  const personas = rows.map(rowToPersona)
  if (!pool) {
    companionsCache = { personas, expiresAt: now + CACHE_TTL_MS }
  }
  return personas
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

/**
 * Upserts the full persona catalog into Postgres in batches while preserving
 * live counters. Runs in under a second for 2,242+ rows.
 */
export async function upsertPersonasInDb(
  personas: readonly SeedablePersona[],
  pool?: Pool | null,
): Promise<number> {
  const db = await requirePool(pool)
  const client = await db.connect()
  let broken = false
  const BATCH = 200
  const COLS = 24
  try {
    await client.query('BEGIN')
    for (let start = 0; start < personas.length; start += BATCH) {
      const slice = personas.slice(start, start + BATCH)
      const params: unknown[] = []
      const tuples: string[] = []
      for (let i = 0; i < slice.length; i++) {
        const normalized = withSeedGallery(cleanImportedPersona({ ...slice[i], imagePrompt: slice[i].imagePrompt ?? '' }))
        const base = i * COLS
        tuples.push(
          `($${base + 1}, $${base + 2}, $${base + 3}, $${base + 4}, $${base + 5}::jsonb, $${base + 6}, $${base + 7}::jsonb, $${base + 8}, $${base + 9}, ` +
          `$${base + 10}, $${base + 11}, $${base + 12}, $${base + 13}, $${base + 14}, ` +
          `$${base + 15}, $${base + 16}, $${base + 17}::jsonb, $${base + 18}::jsonb, $${base + 19}, $${base + 20}, ` +
          `$${base + 21}, $${base + 22}, $${base + 23}, $${base + 24}, now())`,
        )
        params.push(
          normalized.id, normalized.name, normalized.tagline, normalized.description,
          JSON.stringify(normalized.backstory ?? []), normalized.category,
          JSON.stringify(normalized.tags), normalized.kind, normalized.gender ?? 'nonbinary',
          normalized.isFictional, normalized.ageGate, normalized.systemPrompt, normalized.openingLine, normalized.imagePrompt ?? '',
          normalized.avatarURL ?? null, normalized.thumbnail ?? null,
          JSON.stringify(normalized.images), JSON.stringify(normalized.credits ?? []),
          normalized.voiceId, normalized.voiceProvider,
          normalized.reviewRequired, normalized.visible, normalized.sortOrder, normalized.version,
        )
      }
      await client.query(
        `INSERT INTO personas (
           id, name, tagline, description, backstory, category, tags, kind, gender,
           is_fictional, age_gate, system_prompt, opening_line, image_prompt,
           avatar_url, thumbnail, images, credits, voice_id, voice_provider,
           review_required, visible, sort_order, version, updated_at
         ) VALUES ${tuples.join(',\n')}
         ON CONFLICT (id) DO UPDATE SET
           name = EXCLUDED.name,
           tagline = EXCLUDED.tagline,
           description = EXCLUDED.description,
           backstory = EXCLUDED.backstory,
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
        params,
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
