import { afterEach, beforeAll, describe, expect, it } from 'vitest'

// config.ts validates process.env when it is first imported, so the required
// fields are set before any dynamic import (same approach as config.test.ts).
const minimalEnv = {
  FIREBASE_SERVICE_ACCOUNT_JSON: 'test',
  TOGETHER_AI_API_KEY: 'test',
  AWS_ACCESS_KEY_ID: 'test',
  AWS_SECRET_ACCESS_KEY: 'test',
  AWS_S3_BUCKET: 'test',
  VAPI_PUBLIC_KEY: 'test',
  VAPI_ASSISTANT_ID: 'test',
  VAPI_WEBHOOK_SECRET: 'test',
  REVENUECAT_WEBHOOK_SECRET: 'test',
}

describe('JOURNAL_DATABASE_URL is optional', () => {
  beforeAll(() => {
    Object.assign(process.env, minimalEnv)
    delete process.env.JOURNAL_DATABASE_URL
  })

  afterEach(async () => {
    const { closeJournalPool } = await import('./journalDb.js')
    await closeJournalPool()
  })

  it('config parses without the variable', async () => {
    const { schema } = await import('../config.js')
    const parsed = schema.safeParse(minimalEnv)
    expect(parsed.success).toBe(true)
    expect(parsed.data!.JOURNAL_DATABASE_URL).toBeUndefined()
  })

  it('config parses with the variable', async () => {
    const { schema } = await import('../config.js')
    const url = 'postgres://app@127.0.0.1:5432/journal'
    expect(schema.parse({ ...minimalEnv, JOURNAL_DATABASE_URL: url }).JOURNAL_DATABASE_URL).toBe(url)
  })

  it('the pool accessor returns null when the variable is absent', async () => {
    const { config } = await import('../config.js')
    expect(config.JOURNAL_DATABASE_URL).toBeUndefined()
    const { journalPool } = await import('./journalDb.js')
    expect(journalPool()).toBeNull()
    expect(journalPool('')).toBeNull()
  })

  it('creates one lazy pool for a URL and opens no connection until a query runs', async () => {
    const { journalPool } = await import('./journalDb.js')
    const url = 'postgres://app@127.0.0.1:1/journal'
    const pool = journalPool(url)
    expect(pool).not.toBeNull()
    expect(journalPool(url)).toBe(pool)
    expect(pool!.totalCount).toBe(0)
  })

  it('a refused connection rejects the query and leaves the process running', async () => {
    const { journalPool } = await import('./journalDb.js')
    const pool = journalPool('postgres://app@127.0.0.1:1/journal')!
    await expect(pool.query('SELECT 1')).rejects.toThrow()
    expect(pool.totalCount).toBe(0)
  })
})
