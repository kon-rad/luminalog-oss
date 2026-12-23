import { randomUUID } from 'node:crypto'
import { Client, Pool } from 'pg'
import { afterAll, beforeAll, describe, expect, it } from 'vitest'
import { runJournalMigrations } from '../db/migrate'
import { deleteJournalCatalogData, sqlJournalCatalogRows } from '../accountDeletion/journalCatalogData'
import { loadAllSeedPersonas } from '../scripts/seedPersonas'
import {
  clearPersonaCache,
  deletePersonaFavoriteInDb,
  getAvailablePersonaFromDb,
  isPersonaFavoriteInDb,
  listAvailablePersonasFromDb,
  listCompanionPersonasFromDb,
  setPersonaFavoriteInDb,
  upsertPersonasInDb,
} from './store'

const url = process.env.TEST_JOURNAL_DATABASE_URL

describe.skipIf(!url)('personas Postgres store', () => {
  let pool: Pool

  beforeAll(async () => {
    const client = new Client({ connectionString: url })
    await client.connect()
    try { await runJournalMigrations(client) } finally { await client.end() }
    pool = new Pool({ connectionString: url })
  })

  afterAll(async () => {
    clearPersonaCache()
    await pool?.end()
  })

  it('seeds all 2,242 master personas, serves companions with gender-matched voices, isolates per-user favorites with RLS, and cleans up on account deletion', async () => {
    const seeded = loadAllSeedPersonas()
    const count = await upsertPersonasInDb(seeded, pool)
    expect(count).toBe(2242)

    // Re-seeding is idempotent and preserves row count.
    expect(await upsertPersonasInDb(seeded, pool)).toBe(2242)

    const alice = `user-${randomUUID()}`
    const bob = `user-${randomUUID()}`

    const listed = await listAvailablePersonasFromDb(alice, undefined, pool)
    expect(listed.personas).toHaveLength(2242)
    expect(listed.favoriteIds.size).toBe(0)

    const companions = await listCompanionPersonasFromDb(pool)
    expect(companions).toHaveLength(2242)

    const lincoln = await getAvailablePersonaFromDb('abraham-lincoln', pool)
    expect(lincoln?.gender).toBe('male')
    expect(['am_adam', 'am_michael', 'am_puck', 'bm_george', 'bm_fable']).toContain(lincoln?.voiceId)
    expect(lincoln?.credits?.length).toBeGreaterThanOrEqual(1)

    const einstein = await getAvailablePersonaFromDb('albert-einstein', pool)
    expect(einstein?.voiceId).toBe('bm_fable')
    expect(einstein?.gender).toBe('male')

    // Favorites: isolated per user via RLS.
    expect(await setPersonaFavoriteInDb(alice, 'albert-einstein', pool)).toBe(true)
    expect(await setPersonaFavoriteInDb(alice, 'nonexistent-persona', pool)).toBe(false)
    expect(await isPersonaFavoriteInDb(alice, 'albert-einstein', pool)).toBe(true)
    expect(await isPersonaFavoriteInDb(bob, 'albert-einstein', pool)).toBe(false)

    // Account deletion removes persona_favorites.
    await deleteJournalCatalogData(sqlJournalCatalogRows(pool), alice)
    expect(await isPersonaFavoriteInDb(alice, 'albert-einstein', pool)).toBe(false)

    // Unfavoriting is idempotent even when absent.
    await deletePersonaFavoriteInDb(alice, 'albert-einstein', pool)
  })
})
