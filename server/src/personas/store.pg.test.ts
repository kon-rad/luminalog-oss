import { randomUUID } from 'node:crypto'
import { Client, Pool } from 'pg'
import { afterAll, beforeAll, describe, expect, it } from 'vitest'
import { runJournalMigrations } from '../db/migrate'
import { deleteJournalCatalogData, sqlJournalCatalogRows } from '../accountDeletion/journalCatalogData'
import { loadAllSeedPersonas } from '../scripts/seedPersonas'
import { SqlCatalogStore } from '../services/vault/catalogStore'
import { commitItems, switchToVault } from '../services/vault/vaultFixture'
import {
  clearPersonaCache,
  deletePersonaFavoriteInDb,
  getAvailablePersonaFromDb,
  isPersonaFavoriteInDb,
  listAvailablePersonasFromDb,
  listCompanionPersonasFromDb,
  recordPersonaConversationInDb,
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

  it('seeds all 400 personas, serves companions with gender-matched voices, isolates per-user favorites/stats with RLS, and cleans up on account deletion', async () => {
    const seeded = loadAllSeedPersonas()
    const count = await upsertPersonasInDb(seeded, pool)
    expect(count).toBe(400)

    // Re-seeding is idempotent and preserves row count.
    expect(await upsertPersonasInDb(seeded, pool)).toBe(400)

    const alice = `user-${randomUUID()}`
    const bob = `user-${randomUUID()}`

    const listed = await listAvailablePersonasFromDb(alice, undefined, pool)
    expect(listed.personas).toHaveLength(400)
    expect(listed.favoriteIds.size).toBe(0)

    const companions = await listCompanionPersonasFromDb(true, pool)
    expect(companions).toHaveLength(398)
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

    // Conversation stats & ratings against Postgres vault_items.
    const catalog = new SqlCatalogStore(pool)
    await switchToVault(catalog, alice)
    const callId = `companion-${randomUUID()}`
    const textId = `companion-${randomUUID()}`
    await commitItems(catalog, alice, [
      { itemId: callId, itemType: 'chat', flags: { personaId: 'albert-einstein', kind: 'voice' } },
      { itemId: textId, itemType: 'chat', flags: { personaId: 'albert-einstein', kind: 'text' } },
    ])

    expect(await recordPersonaConversationInDb(alice, 'albert-einstein', callId, undefined, pool)).toBe('ok')
    expect(await recordPersonaConversationInDb(alice, 'albert-einstein', callId, undefined, pool)).toBe('ok')
    expect(await recordPersonaConversationInDb(alice, 'albert-einstein', callId, 5, pool)).toBe('ok')
    expect(await recordPersonaConversationInDb(alice, 'albert-einstein', callId, 5, pool)).toBe('ok')
    expect(await recordPersonaConversationInDb(alice, 'albert-einstein', callId, 3, pool)).toBe('rated')
    expect(await recordPersonaConversationInDb(bob, 'albert-einstein', callId, 5, pool)).toBe('forbidden')
    expect(await recordPersonaConversationInDb(alice, 'albert-einstein', textId, 4, pool)).toBe('forbidden')

    const { rows } = await pool.query(
      'SELECT chat_count, rating_count, rating_sum FROM personas WHERE id = $1',
      ['albert-einstein'],
    )
    expect(rows[0]).toEqual({ chat_count: 1, rating_count: 1, rating_sum: 5 })

    // Re-seeding preserves accumulated counters.
    await upsertPersonasInDb(seeded, pool)
    const afterReseed = await pool.query(
      'SELECT chat_count, rating_count, rating_sum FROM personas WHERE id = $1',
      ['albert-einstein'],
    )
    expect(afterReseed.rows[0]).toEqual({ chat_count: 1, rating_count: 1, rating_sum: 5 })

    // Account deletion removes persona_favorites and persona_conversation_stats.
    await deleteJournalCatalogData(sqlJournalCatalogRows(pool), alice)
    expect(await isPersonaFavoriteInDb(alice, 'albert-einstein', pool)).toBe(false)

    // Unfavoriting is idempotent even when absent.
    await deletePersonaFavoriteInDb(alice, 'albert-einstein', pool)
  })
})
