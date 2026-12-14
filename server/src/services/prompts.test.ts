import { describe, it, expect } from 'vitest'
import { CONVERSATION_INSTRUCTION, conversationMessages, PROMPTS, DEFAULT_SUMMARY_SYSTEM_PROMPT, HANDWRITING_TRANSCRIPTION, HANDWRITING_TRANSCRIPTION_V2, stripWrapperFence, withShortReplies, SHORT_REPLIES_INSTRUCTION } from './prompts'

describe('PROMPTS.summary', () => {
  it('injects type, system prompt and word length', () => {
    const p = PROMPTS.summary('voice', { wordLength: 40, systemPrompt: 'Be brief about {type}.' })
    expect(p).toContain('voice')          // {type} substituted
    expect(p).toContain('Be brief about voice.')
    expect(p).toMatch(/40 words/)
  })
})

describe('regular conversation context', () => {
  it('keeps journal evidence out of system instructions and preserves the latest words verbatim', () => {
    const history = [{ role: 'assistant', content: 'How was rehearsal?' }]
    const messages = conversationMessages(history, 'What happened?', 'Ada', 'I write poetry.',
      { age: '30', goals: 'Build things' }, 'Past entry', 'Focal entry', '2026-12-02', 'Today entry',
      'Important fact', 'Recent thread')
    expect(messages[0]).toEqual({ role: 'system', content: CONVERSATION_INSTRUCTION })
    expect(messages[1].role).toBe('user')
    for (const value of ['I write poetry.', '- Age: 30', '- Goals: Build things', 'Past entry', 'Focal entry',
      '2026-12-02', 'Today entry', 'Important fact', 'Recent thread']) expect(messages[1].content).toContain(value)
    expect(messages.slice(2)).toEqual([...history, { role: 'user', content: 'What happened?' }])
  })

  it('sends only the opening instruction when evidence is empty', () => {
    expect(conversationMessages([], undefined, '', '', {}, '')).toEqual([
      { role: 'system', content: CONVERSATION_INSTRUCTION }, { role: 'user', content: PROMPTS.openConversation },
    ])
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

describe('stripWrapperFence', () => {
  it('unwraps ```markdown, ```md and bare fences', () => {
    expect(stripWrapperFence('```markdown\n# Day\n\n- one\n```')).toBe('# Day\n\n- one')
    expect(stripWrapperFence('```md\nhello\n```')).toBe('hello')
    expect(stripWrapperFence('```\nhello\r\n```')).toBe('hello')
  })
  it('leaves unfenced text, inner fences and unterminated fences alone', () => {
    expect(stripWrapperFence('plain text')).toBe('plain text')
    expect(stripWrapperFence('a\n```\ncode\n```\nb')).toBe('a\n```\ncode\n```\nb')
    expect(stripWrapperFence('```markdown\nno close')).toBe('```markdown\nno close')
    expect(stripWrapperFence('```markdown\na\n```\nb\n```')).toBe('```markdown\na\n```\nb\n```')
  })
})

describe('handwriting prompts', () => {
  it('keeps v1 unchanged and v2 forbids code-block wrapping', () => {
    expect(HANDWRITING_TRANSCRIPTION.id).toBe('handwriting-transcription-v1')
    expect(HANDWRITING_TRANSCRIPTION.text).toContain('into clean Markdown')
    expect(HANDWRITING_TRANSCRIPTION_V2.id).toBe('handwriting-transcription-v2')
    expect(HANDWRITING_TRANSCRIPTION_V2.text).toContain('without wrapping it in a code block')
  })
})

describe('withShortReplies', () => {
  const messages = [{ role: 'system', content: 'Be warm.' }, { role: 'user', content: 'Hi' }]
  it('adds the short-reply line to the system message only when on', () => {
    const out = withShortReplies(messages, true)
    expect(out[0].content).toBe(`Be warm.\n\n${SHORT_REPLIES_INSTRUCTION}`)
    expect(out[1]).toEqual(messages[1])
    expect(messages[0].content).toBe('Be warm.')
  })
  it.each([undefined, false, 'true', 1, null])('leaves the prompt alone for %s', value => {
    expect(withShortReplies(messages, value)).toBe(messages)
  })
})
