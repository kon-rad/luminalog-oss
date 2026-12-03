import { describe, it, expect } from 'vitest'
import { PROMPTS, DEFAULT_SUMMARY_SYSTEM_PROMPT } from './prompts'

describe('PROMPTS.summary', () => {
  it('injects type, system prompt and word length', () => {
    const p = PROMPTS.summary('voice', { wordLength: 40, systemPrompt: 'Be brief about {type}.' })
    expect(p).toContain('voice')          // {type} substituted
    expect(p).toContain('Be brief about voice.')
    expect(p).toMatch(/40 words/)
  })
})

describe('PROMPTS.chatSystem', () => {
  it('includes the user name and bio', () => {
    const p = PROMPTS.chatSystem('Ada Lovelace', 'I write poetry.', {}, 'Entry about poems.')
    expect(p).toContain('Ada Lovelace')
    expect(p).toContain('I write poetry.')
    expect(p).toContain('Entry about poems.')
  })

  it('degrades gracefully with an empty name', () => {
    const p = PROMPTS.chatSystem('', 'bio', {}, 'ctx')
    expect(p).not.toContain('USER\'S NAME:')
  })

  it('includes filled profile fields and omits empty ones', () => {
    const p = PROMPTS.chatSystem('Ada', 'bio', { age: '30', goals: 'Build things' }, '')
    expect(p).toContain('USER PROFILE:')
    expect(p).toContain('- Age: 30')
    expect(p).toContain('- Goals: Build things')
    expect(p).not.toContain('- Lives in:')
  })

  it('omits the profile block entirely when no fields are set', () => {
    const p = PROMPTS.chatSystem('Ada', 'bio', {}, '')
    expect(p).not.toContain('USER PROFILE:')
  })

  it('includes memory, today entries, recent threads, and current date/time when provided', () => {
    const p = PROMPTS.chatSystem(
      'Ada', 'bio', {}, 'Past entry', 'Focal entry',
      '2026-12-02 22:00 MYT', 'Today entry', '- goal: Ship Argo', '- 2026-12-01: launch scope',
    )
    expect(p).toContain('CURRENT DATE & TIME: 2026-12-02 22:00 MYT')
    expect(p).toContain('WHAT YOU REMEMBER ABOUT THEIR LIFE')
    expect(p).toContain('- goal: Ship Argo')
    expect(p).toContain("TODAY'S JOURNAL ENTRIES")
    expect(p).toContain('Today entry')
    expect(p).toContain('RECENT OPEN THREADS & MOMENTUM')
    expect(p).toContain('- 2026-12-01: launch scope')
    expect(p).not.toContain('\u2014')
  })
})

describe('PROMPTS.voiceChat', () => {
  it('includes the user name and bio', () => {
    const p = PROMPTS.voiceChat('Ada Lovelace', 'I write poetry.', {}, 'Entry about poems.')
    expect(p).toContain('Ada Lovelace')
    expect(p).toContain('I write poetry.')
  })

  it('includes the profile block when fields are set', () => {
    const p = PROMPTS.voiceChat('Ada', 'bio', { location: 'Berlin' }, '')
    expect(p).toContain('USER PROFILE:')
    expect(p).toContain('- Lives in: Berlin')
  })

  it('includes the memory block when memory is provided', () => {
    const p = PROMPTS.voiceChat('Ada', 'bio', {}, '', undefined, undefined, undefined, 'This week so far: You shipped.')
    expect(p).toContain('WHAT YOU REMEMBER ABOUT THEIR LIFE')
    expect(p).toContain('This week so far: You shipped.')
  })

  it('omits the memory block when memory is absent', () => {
    expect(PROMPTS.voiceChat('Ada', 'bio', {}, '')).not.toContain('WHAT YOU REMEMBER')
  })

  it('renders opening turn instructions and recent threads when isOpening is true', () => {
    const p = PROMPTS.voiceChat(
      'Ada', 'bio', {}, '', undefined, '2026-12-02 22:00 MYT',
      undefined, '- goal: Ship Argo', '- 2026-12-01: launch scope', true,
    )
    expect(p).toContain('RECENT OPEN THREADS & MOMENTUM')
    expect(p).toContain('OPENING TURN:')
    expect(p).toContain('one of the recent open threads above')
    expect(p).not.toContain('\u2014')
  })
})

describe('DEFAULT_SUMMARY_SYSTEM_PROMPT', () => {
  it('is the canonical summary prompt text living in prompts.ts', () => {
    expect(DEFAULT_SUMMARY_SYSTEM_PROMPT).toContain('{type}')
    expect(DEFAULT_SUMMARY_SYSTEM_PROMPT).toContain('second person')
  })
})

describe('PROMPTS.dailyReport', () => {
  const p = PROMPTS.dailyReport({
    name: 'Sam',
    todayText: 'Rested all day.',
    relatedContext: 'Past: worked too hard.',
    topEmotions: [{ name: 'Calmness', score: 0.8 }],
  })
  it('demands strict JSON with the five keys', () => {
    expect(p).toMatch(/insights/); expect(p).toMatch(/findings/)
    expect(p).toMatch(/gem/); expect(p).toMatch(/emotionSummary/)
    expect(p).toMatch(/imageQuery/); expect(p).toMatch(/JSON/i)
  })
  it('encodes the public/share-safe privacy constraints', () => {
    expect(p).toMatch(/public|shareable|share/i)
    expect(p).toMatch(/never|do not|don't/i)
    expect(p).toMatch(/name|people|place|health|financ/i)
  })
})

describe('PROMPTS.userFacts', () => {
  const p = PROMPTS.userFacts({
    entriesBlock: '[e1 | 2026-09-21]\nI moved.',
    knownFactsBlock: 'f1 | place | Kuching | You live in Kuching.',
    rejectedBlock: '- person: Tom is your cousin.',
  })

  it('includes all three blocks and the JSON contract', () => {
    expect(p).toContain('[e1 | 2026-09-21]\nI moved.')
    expect(p).toContain('f1 | place | Kuching | You live in Kuching.')
    expect(p).toContain('- person: Tom is your cousin.')
    expect(p).toContain('{"ops":[')
  })

  it('keeps history: a change is invalidate plus add, never update or delete', () => {
    expect(p).toContain('"invalidate"')
    expect(p).toContain('Never use "update" for a change over time')
    expect(p).not.toContain('"delete"')
  })

  it('covers 7 general categories, semantic and episodic memories, importance rubric, and speaker guard', () => {
    expect(p).not.toContain('struggle')
    expect(p).toContain('interest')
    expect(p).toContain('identity')
    expect(p).toContain('event')
    expect(p).toContain('"episodic"')
    expect(p).toContain('"semantic"')
    expect(p).toContain('[User]')
    expect(p).toContain('[Argo]')
    expect(p).toContain('beatIds')
  })

  it('contains no em dash', () => {
    expect(p).not.toContain('\u2014')
  })
})

describe('mirrorEchoes length', () => {
  it('asks for at most 140 characters per echo', () => {
    expect(PROMPTS.mirrorEchoes({ journalContext: 'x' })).toContain('at most 140 characters')
  })
})
