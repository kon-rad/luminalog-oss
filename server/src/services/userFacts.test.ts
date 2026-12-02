import { describe, it, expect } from 'vitest'
import {
  parseUserFactsRequest, buildEntriesBlock, buildKnownFactsBlock, buildRejectedBlock, parseUserFactOps,
  USER_FACT_CATEGORIES, USER_FACTS_MAX_ENTRIES, USER_FACTS_ENTRY_MAX_CHARS, USER_FACTS_LIFESTORY_MAX_CHARS,
  USER_FACTS_MAX_KNOWN, USER_FACTS_MAX_REJECTED, USER_FACTS_MAX_OPS,
} from './userFacts'

const entry = (id: string, text = 'I signed the lease in Forest City today.', extra: Record<string, unknown> = {}) =>
  ({ id, date: '2026-09-21', title: 'Lease', text, ...extra })

const known = (ref: string, extra: Record<string, unknown> = {}) => ({
  ref, category: 'place', subject: 'Kuching', statement: 'You live in Kuching.',
  since: '2026-03-02', userAuthored: false, ...extra,
})

describe('parseUserFactsRequest', () => {
  it('exposes the 7 canonical v2 categories without struggle', () => {
    expect(USER_FACT_CATEGORIES).toEqual([
      'person', 'place', 'work', 'interest', 'goal', 'identity', 'event',
    ])
  })

  it('accepts a well-formed v1.0 body without sourceKind or beats', () => {
    const rejected = [{ category: 'person', statement: 'Tom is your cousin.' }]
    expect(parseUserFactsRequest({ entries: [entry('e1')], facts: [known('f1')], rejected }))
      .toEqual({ entries: [entry('e1')], facts: [known('f1')], rejected })
  })

  it('accepts sourceKind, beats hints, and 6000 chars for lifeStory sittings', () => {
    const longLifeStory = 'a'.repeat(USER_FACTS_LIFESTORY_MAX_CHARS + 500)
    const r = parseUserFactsRequest({
      entries: [
        entry('lifeStory:c1', longLifeStory, { sourceKind: 'lifeStory' }),
        entry('journal:e1', 'Moved back to Tokyo.', {
          sourceKind: 'journal',
          beats: [
            { id: 'b0', text: 'Decided to move back to Tokyo', kind: 'event' },
            { id: 'b0', text: 'Duplicate id ignored', kind: 'event' },
            { id: 'b1', text: '', kind: 'feeling' },
          ],
        }),
      ],
    }) as any
    expect(r.entries[0].sourceKind).toBe('lifeStory')
    expect(r.entries[0].text).toHaveLength(USER_FACTS_LIFESTORY_MAX_CHARS)
    expect(r.entries[1].beats).toEqual([
      { id: 'b0', text: 'Decided to move back to Tokyo', kind: 'event' },
    ])
  })

  it('maps legacy v1 categories in incoming known and rejected facts', () => {
    const r = parseUserFactsRequest({
      entries: [entry('e1')],
      facts: [
        known('f1', { category: 'struggle' }),
        known('f2', { category: 'lifeEvent' }),
        known('f3', { category: 'commitment' }),
        known('f4', { category: 'preference' }),
        known('f5', { category: 'value' }),
      ],
      rejected: [{ category: 'struggle', statement: 'Old item.' }],
    }) as any
    expect(r.facts.map((f: any) => f.category)).toEqual(['event', 'event', 'goal', 'interest', 'identity'])
    expect(r.rejected).toEqual([{ category: 'event', statement: 'Old item.' }])
  })

  it('defaults facts and rejected to empty lists', () => {
    expect(parseUserFactsRequest({ entries: [entry('e1')] }))
      .toEqual({ entries: [entry('e1')], facts: [], rejected: [] })
  })

  it('rejects a body with no entries', () => {
    expect(parseUserFactsRequest({ entries: [] })).toEqual({ error: 'No entries to read' })
    expect(parseUserFactsRequest(undefined)).toEqual({ error: 'No entries to read' })
  })

  it('rejects more than the entry cap instead of dropping any', () => {
    const many = Array.from({ length: USER_FACTS_MAX_ENTRIES + 1 }, (_, i) => entry(`e${i}`))
    expect(parseUserFactsRequest({ entries: many })).toEqual({ error: 'Too many entries' })
  })

  it('rejects a malformed or duplicate entry instead of dropping it', () => {
    expect(parseUserFactsRequest({ entries: [entry('e1'), { id: 'e2', date: 'yesterday', text: 'x' }] }))
      .toEqual({ error: 'Invalid entry' })
    expect(parseUserFactsRequest({ entries: [entry('e1'), entry('e1')] }))
      .toEqual({ error: 'Invalid entry' })
    expect(parseUserFactsRequest({ entries: [{ id: 'e1', date: '2026-09-21', text: '   ' }] }))
      .toEqual({ error: 'Invalid entry' })
  })

  it('truncates long non-lifeStory entry text to 3000 chars', () => {
    const r = parseUserFactsRequest({ entries: [entry('e1', 'x'.repeat(5000))] }) as any
    expect(r.entries[0].text).toHaveLength(USER_FACTS_ENTRY_MAX_CHARS)
  })

  it('drops malformed known and rejected facts and caps both lists', () => {
    const facts = [
      known('f1'), known('f1'), known('f2', { category: 'pet' }),
      known('f3', { statement: '' }), known('f4', { since: 'March' }),
    ]
    const r = parseUserFactsRequest({
      entries: [entry('e1')], facts, rejected: [{ category: 'pet', statement: 'x' }],
    }) as any
    expect(r.facts.map((f: any) => f.ref)).toEqual(['f1', 'f4'])
    expect(r.facts[1].since).toBeNull()
    expect(r.rejected).toEqual([])

    const lots = Array.from({ length: USER_FACTS_MAX_KNOWN + 10 }, (_, i) => known(`f${i}`))
    const tombs = Array.from({ length: USER_FACTS_MAX_REJECTED + 10 }, (_, i) => ({ category: 'goal', statement: `g${i}` }))
    const capped = parseUserFactsRequest({ entries: [entry('e1')], facts: lots, rejected: tombs }) as any
    expect(capped.facts).toHaveLength(USER_FACTS_MAX_KNOWN)
    expect(capped.facts[0].ref).toBe('f0')
    expect(capped.rejected).toHaveLength(USER_FACTS_MAX_REJECTED)
  })
})

describe('prompt blocks', () => {
  it('labels each entry with its id, date, optional sourceKind, title, and concept map beats', () => {
    expect(buildEntriesBlock([
      entry('e1'),
      { id: 'call:c2', sourceKind: 'voiceCall', date: '2026-09-22', title: 'Evening call', text: '[User]: Hi.' },
      {
        id: 'journal:e3',
        sourceKind: 'journal',
        date: '2026-09-23',
        title: '',
        text: 'Moved back.',
        beats: [{ id: 'b0', text: 'Moved back to Tokyo', kind: 'event' }],
      },
    ])).toBe(
      '[e1 | 2026-09-21 | Lease]\nI signed the lease in Forest City today.\n\n---\n\n' +
      '[call:c2 | 2026-09-22 | voiceCall | Evening call]\n[User]: Hi.\n\n---\n\n' +
      '[journal:e3 | 2026-09-23]\nMoved back.\n\nCONCEPT MAP BEATS:\n- [b0 | event]: Moved back to Tokyo',
    )
  })

  it("renders known facts one per line and marks the user's own", () => {
    expect(buildKnownFactsBlock([
      known('f1') as any,
      known('f2', { subject: '', since: null, userAuthored: true }) as any,
    ])).toBe(
      'f1 | place | Kuching | You live in Kuching. | since 2026-03-02\n' +
      'f2 | place | (no subject) | You live in Kuching. | written by the user',
    )
  })

  it('says so when there are no known or rejected facts', () => {
    expect(buildKnownFactsBlock([])).toBe('(none yet)')
    expect(buildRejectedBlock([])).toBe('(none)')
    expect(buildRejectedBlock([{ category: 'person', statement: 'Tom is your cousin.' }]))
      .toBe('- person: Tom is your cousin.')
  })
})

describe('parseUserFactOps', () => {
  const ctx = {
    entryIds: new Set(['e1', 'e2']),
    refs: new Set(['f1', 'f2']),
    beatIdsByEntry: new Map([
      ['e1', new Set(['b0', 'b1'])],
      ['e2', new Set(['b2'])],
    ]),
  }
  const parse = (ops: unknown[]) => parseUserFactOps(JSON.stringify({ ops }), ctx)

  it('keeps well-formed ops of every kind with memoryKind, clamped importance, and validated beatIds', () => {
    const ops = [
      {
        op: 'add', category: 'place', memoryKind: 'semantic', importance: 8,
        subject: 'Forest City', statement: 'You live in Forest City.', evidence: ['e2'], beatIds: ['b2', 'b999'],
      },
      {
        op: 'add', category: 'event', memoryKind: 'episodic', importance: 15,
        subject: 'Lease signing', statement: 'You signed your apartment lease.', evidence: ['e1'],
      },
      {
        op: 'add', category: 'interest', importance: 1,
        subject: 'Matcha', statement: 'You enjoy ceremonial matcha.', evidence: ['e1'],
      },
      { op: 'invalidate', ref: 'f1', reason: 'You moved.', evidence: ['e2'] },
      {
        op: 'update', ref: 'f2', statement: 'Maya is your younger sister in Warsaw.',
        importance: 7.4, evidence: ['e1'], beatIds: ['b0', 'b2'],
      },
    ]
    expect(parse(ops)).toEqual([
      {
        op: 'add', category: 'place', memoryKind: 'semantic', importance: 8,
        subject: 'Forest City', statement: 'You live in Forest City.', evidence: ['e2'], beatIds: ['b2'],
      },
      {
        op: 'add', category: 'event', memoryKind: 'episodic', importance: 10,
        subject: 'Lease signing', statement: 'You signed your apartment lease.', evidence: ['e1'],
      },
      {
        op: 'add', category: 'interest', memoryKind: 'semantic', importance: 3,
        subject: 'Matcha', statement: 'You enjoy ceremonial matcha.', evidence: ['e1'],
      },
      { op: 'invalidate', ref: 'f1', reason: 'You moved.', evidence: ['e2'] },
      {
        op: 'update', ref: 'f2', statement: 'Maya is your younger sister in Warsaw.',
        importance: 7, evidence: ['e1'], beatIds: ['b0'],
      },
    ])
  })

  it('rejects removed category struggle on add ops', () => {
    expect(parse([
      { op: 'add', category: 'struggle', subject: 'Sleep', statement: 'You struggle with sleep.', evidence: ['e1'] },
    ])).toEqual([])
  })

  it('keeps a confirm with beatIds and defaults a missing invalidate reason to empty', () => {
    expect(parse([
      { op: 'confirm', ref: 'f1', evidence: ['e1'], beatIds: ['b1', 'b1'] },
      { op: 'invalidate', ref: 'f2', evidence: ['e2'] },
    ])).toEqual([
      { op: 'confirm', ref: 'f1', evidence: ['e1'], beatIds: ['b1'] },
      { op: 'invalidate', ref: 'f2', reason: '', evidence: ['e2'] },
    ])
  })

  it('removes unknown and repeated evidence ids and drops ops left with none', () => {
    expect(parse([
      { op: 'confirm', ref: 'f1', evidence: ['e1', 'zz', 'e1'] },
      { op: 'confirm', ref: 'f2', evidence: ['zz'] },
    ])).toEqual([{ op: 'confirm', ref: 'f1', evidence: ['e1'] }])
  })

  it('drops unknown refs, unknown kinds, incomplete ops, and a second op on the same ref', () => {
    expect(parse([
      { op: 'confirm', ref: 'f9', evidence: ['e1'] },
      { op: 'delete', ref: 'f1', evidence: ['e1'] },
      { op: 'update', ref: 'f1', evidence: ['e1'] },
      { op: 'add', category: 'pet', subject: 'Rex', statement: 'You have a dog.', evidence: ['e1'] },
      { op: 'add', category: 'goal', subject: '', statement: 'Run a marathon.', evidence: ['e1'] },
      { op: 'confirm', ref: 'f1', evidence: ['e1'] },
      { op: 'invalidate', ref: 'f1', reason: 'x', evidence: ['e1'] },
    ])).toEqual([{ op: 'confirm', ref: 'f1', evidence: ['e1'] }])
  })

  it('caps the number of ops at 30', () => {
    expect(USER_FACTS_MAX_OPS).toBe(30)
    const many = Array.from({ length: USER_FACTS_MAX_OPS + 5 }, (_, i) =>
      ({ op: 'add', category: 'goal', subject: `G${i}`, statement: `Goal ${i}.`, evidence: ['e1'] }))
    expect(parse(many)).toHaveLength(USER_FACTS_MAX_OPS)
  })

  it('tolerates prose around the JSON and accepts an empty list', () => {
    expect(parseUserFactOps('Sure:\n{"ops":[]}\nDone', ctx)).toEqual([])
  })

  it('returns null for a reply without an ops array', () => {
    expect(parseUserFactOps('I cannot help with that.', ctx)).toBeNull()
    expect(parseUserFactOps('{"facts":[]}', ctx)).toBeNull()
    expect(parseUserFactOps('{not json}', ctx)).toBeNull()
  })
})
