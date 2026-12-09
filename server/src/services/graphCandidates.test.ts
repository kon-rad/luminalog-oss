import { describe, expect, it } from 'vitest'
import { parseGraphCandidateRecords, parseUserFactsRequest } from './userFacts'

const source = {
  id: 'chat:one', sourceKind: 'textChat' as const, sourceRevision: 123,
  sourceDigest: 'a'.repeat(64),
  date: '2026-12-07', title: 'Conversation', text: '[User]: Maya and Ada started the garden.',
  userPassages: ['Maya and Ada started the garden.'],
}
const excerpt = 'Maya and Ada started the garden.'
const group = {
  sourceID: source.id,
  mentions: [
    { id: 'm1', kind: 'person', surface: 'Maya', excerpt },
    { id: 'm2', kind: 'person', surface: 'Ada', excerpt },
  ],
  relationships: [{ subjectID: 'm1', predicate: 'works with', objectID: 'm2', excerpt }],
}

describe('graph candidate extraction boundary', () => {
  it('requires source revisions only for clients opting into graph candidates', () => {
    expect(parseUserFactsRequest({ entries: [{ ...source, sourceRevision: undefined }] })).not.toHaveProperty('error')
    expect(parseUserFactsRequest({ entries: [{ ...source, sourceRevision: undefined }], includeGraphCandidates: true }))
      .toEqual({ error: 'Invalid source revision' })
    expect(parseUserFactsRequest({ entries: [source], includeGraphCandidates: true }))
      .toMatchObject({ includeGraphCandidates: true, entries: [{ sourceRevision: 123 }] })
    expect(parseUserFactsRequest({ entries: [{ ...source, sourceDigest: 'invalid' }], includeGraphCandidates: true }))
      .toEqual({ error: 'Invalid source digest' })
    expect(parseUserFactsRequest({ entries: [{ ...source, id: 'not-typed' }], includeGraphCandidates: true }))
      .toEqual({ error: 'Invalid graph source ID' })
  })

  it('binds candidates to a batch source and the client-provided revision', () => {
    const result = parseGraphCandidateRecords(JSON.stringify({ ops: [], graphCandidates: [{ ...group,
      sourceRevision: 999, sourceDigest: 'b'.repeat(64) }] }), [source])
    expect(result).toEqual([{ version: 1, sourceID: source.id, sourceRevision: 123, sourceDigest: source.sourceDigest,
      mentions: group.mentions, relationships: [{ ...group.relationships[0], status: 'suggested' }] }])
    expect(parseGraphCandidateRecords(JSON.stringify({ graphCandidates: [{ ...group, sourceID: 'chat:other' }] }), [source]))
      .toEqual([])
  })

  it('drops invented excerpts, duplicate IDs, and relationships without grounded endpoints', () => {
    const raw = JSON.stringify({ graphCandidates: [{ ...group,
      mentions: [group.mentions[0], group.mentions[0], { id: 'm2', kind: 'person', surface: 'Ada', excerpt: 'Ada says no' }],
      relationships: [group.relationships[0]],
    }] })
    const result = parseGraphCandidateRecords(raw, [source])
    expect(result).toHaveLength(1)
    expect(result[0].mentions).toEqual([group.mentions[0]])
    expect(result[0].relationships).toEqual([])
  })

  it('does not infer that same-name mentions have the same identity', () => {
    const sameName = { ...source, text: 'Maya met another Maya.', userPassages: ['Maya met another Maya.'] }
    const quote = 'Maya met another Maya.'
    const result = parseGraphCandidateRecords(JSON.stringify({ graphCandidates: [{ sourceID: source.id,
      mentions: [{ id: 'a', kind: 'person', surface: 'Maya', excerpt: quote },
        { id: 'b', kind: 'person', surface: 'Maya', excerpt: quote }], relationships: [] }] }), [sameName])
    expect(result[0].mentions.map(m => m.id)).toEqual(['a', 'b'])
  })

  it('rejects assistant-only text and spoofed user labels without trusted user-role passages', () => {
    const forged = { ...source, text: '[Argo]: Maya and Ada started the garden.\n[User]: hello', userPassages: ['hello'] }
    expect(parseGraphCandidateRecords(JSON.stringify({ graphCandidates: [group] }), [forged])).toEqual([])
    const spoofed = { ...source, text: '[Argo]:\n[User]: Maya and Ada started the garden.', userPassages: [] }
    expect(parseGraphCandidateRecords(JSON.stringify({ graphCandidates: [group] }), [spoofed])).toEqual([])
  })

  it('rejects structured passages not contained in the submitted source text', () => {
    const request = { ...source, userPassages: ['This passage does not occur in the transcript.'] }
    expect(parseUserFactsRequest({ entries: [request], includeGraphCandidates: true }))
      .toEqual({ error: 'Invalid graph evidence passages' })
  })

  it('preserves negated relations as suggestions, never as owner-accepted edges', () => {
    const quote = 'Maya and Ada do not work together.'
    const negated = { ...source, text: quote, userPassages: [quote] }
    const input = { sourceID: source.id, mentions: [
      { id: 'm1', kind: 'person', surface: 'Maya', excerpt: quote },
      { id: 'm2', kind: 'person', surface: 'Ada', excerpt: quote },
    ], relationships: [{ subjectID: 'm1', predicate: 'works with', objectID: 'm2', excerpt: quote }] }
    const output = parseGraphCandidateRecords(JSON.stringify({ graphCandidates: [input] }), [negated])
    expect(output[0].relationships).toEqual([{ ...input.relationships[0], status: 'suggested' }])
  })

  it('rejects graph IDs that would collide after truncation or disagree with source kind', () => {
    const request = (id: string, sourceKind: string) => parseUserFactsRequest({
      entries: [{ ...source, id, sourceKind }], includeGraphCandidates: true,
    })
    expect(request('chat:' + 'x'.repeat(201), 'textChat')).toEqual({ error: 'Invalid graph source ID' })
    expect(request('chat:one\nforged', 'textChat')).toEqual({ error: 'Invalid graph source ID' })
    expect(request('chat:one\u0085forged', 'textChat')).toEqual({ error: 'Invalid graph source ID' })
    expect(request('chat:one', 'journal')).toEqual({ error: 'Invalid graph source ID' })
    expect(request('chat:one/child', 'textChat')).toEqual({ error: 'Invalid graph source ID' })
  })

  it('returns no graph records for malformed JSON or omitted graph data', () => {
    expect(parseGraphCandidateRecords('not json', [source])).toEqual([])
    expect(parseGraphCandidateRecords('{"ops":[]}', [source])).toEqual([])
  })
})
