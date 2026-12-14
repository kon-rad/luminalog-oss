import { describe, it, expect, beforeAll } from 'vitest'

// The exact set of required (non-optional, non-defaulted) fields on the real Zod
// schema, confirmed by reading config.ts directly. Note this is 9 fields, not 8:
// AWS_S3_BUCKET has no `.default()` and no `.optional()`, so it is required too.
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

describe('config schema defaults (ADR-0138)', () => {
  // `config.ts` runs `schema.safeParse(process.env)` (and exits on failure) at
  // module load time, so process.env must already hold the required fields BEFORE
  // the module is first evaluated. A dynamic import (not a static one, which ESM
  // hoists ahead of this file's own top-level code) lets us set them first.
  beforeAll(() => {
    Object.assign(process.env, minimalEnv)
  })

  it('defaults AI_PROVIDER to venice as of ADR-0139', async () => {
    const { schema } = await import('./config.js')
    const parsed = schema.parse(minimalEnv)
    expect(parsed.AI_PROVIDER).toBe('venice')
  })

  it('defaults the Venice chat model to DeepSeek V4.1 Flash Uncensored', async () => {
    const { schema } = await import('./config.js')
    expect(schema.parse(minimalEnv).VENICE_CHAT_MODEL).toBe('deepseek-v4-1-flash-uncensored')
  })

  it('defaults the legacy daily credit cap to 200 and requires no new variable', async () => {
    const { schema } = await import('./config.js')
    expect(schema.parse(minimalEnv).CREDITS_LEGACY_DAILY_CAP_CREDITS).toBe(200)
    expect(schema.parse({ ...minimalEnv, CREDITS_LEGACY_DAILY_CAP_CREDITS: '50' }).CREDITS_LEGACY_DAILY_CAP_CREDITS).toBe(50)
  })

  it('falls back to the default cap on a malformed value instead of failing boot', async () => {
    const { schema } = await import('./config.js')
    expect(schema.safeParse({ ...minimalEnv, CREDITS_LEGACY_DAILY_CAP_CREDITS: 'lots' }).success).toBe(true)
    expect(schema.parse({ ...minimalEnv, CREDITS_LEGACY_DAILY_CAP_CREDITS: 'lots' }).CREDITS_LEGACY_DAILY_CAP_CREDITS).toBe(200)
    expect(schema.parse({ ...minimalEnv, CREDITS_LEGACY_DAILY_CAP_CREDITS: '-5' }).CREDITS_LEGACY_DAILY_CAP_CREDITS).toBe(200)
  })

  it('defaults VOICE_AI_PROVIDER to venice as of ADR-0138', async () => {
    const { schema } = await import('./config.js')
    const parsed = schema.parse(minimalEnv)
    expect(parsed.VOICE_AI_PROVIDER).toBe('venice')
  })

  it('defaults VENICE_EMBEDDING_MODEL to the index-compatible BGE-M3 (ADR-0139)', async () => {
    const { schema } = await import('./config.js')
    const parsed = schema.parse(minimalEnv)
    expect(parsed.VENICE_EMBEDDING_MODEL).toBe('text-embedding-bge-m3')
  })
})
