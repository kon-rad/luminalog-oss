import { describe, expect, it } from 'vitest'
import { canChunkLikeIOS, passages } from './passages'

// Shared fixture. The expected numbers below were produced by compiling the
// iOS `JournalChunker.swift` and running it on this exact text, so a change
// that moves a boundary on either client fails here.
const UNIT = 'Día 1: café ☕️ with \u{1F469}‍\u{1F469}‍\u{1F467}‍\u{1F466} and \u{1F1EF}\u{1F1F5} flags.\r\nNext line\ttabbed  twice.\n'
const FIXTURE = UNIT.repeat(40)

const graphemes = (text: string) => Array.from(new Intl.Segmenter(undefined, { granularity: 'grapheme' }).segment(text), part => part.segment)

describe('passages (JournalChunker v1 parity)', () => {
  it('can count graphemes in the test runtime', () => {
    expect(canChunkLikeIOS()).toBe(true)
  })

  it('cuts the shared fixture at the same boundaries as iOS', () => {
    expect(FIXTURE.length).toBe(3000) // UTF-16 units
    const all = graphemes(FIXTURE)
    expect(all).toHaveLength(2360)

    const chunks = passages(FIXTURE)
    // iOS: [graphemes, UTF-16 units, first scalar, last scalar] per chunk.
    const ios = [
      [600, 760, 0x44, 0x66],
      [600, 761, 0x6c, 0x74],
      [600, 760, 0x65, 0x20],
      [600, 764, 0x1f1ef, 0x4e],
      [360, 456, 0x77, 0x0a],
    ]
    expect(chunks.map(chunk => {
      const scalars = Array.from(chunk)
      return [graphemes(chunk).length, chunk.length, scalars[0].codePointAt(0), scalars[scalars.length - 1].codePointAt(0)]
    })).toEqual(ios)
    // Chunk i starts at grapheme 500 * i and overlaps the next by 100.
    chunks.forEach((chunk, i) => expect(chunk).toBe(all.slice(500 * i, 500 * i + 600).join('')))
  })

  it('matches iOS at the short and split thresholds', () => {
    const sizes = (n: number) => passages('a'.repeat(n)).map(chunk => chunk.length)
    expect(sizes(500)).toEqual([500])
    expect(sizes(501)).toEqual([501])
    expect(sizes(600)).toEqual([600])
    expect(sizes(601)).toEqual([600, 101])
    expect(sizes(1300)).toEqual([600, 600, 300])
  })

  it('gives no chunks for empty text and keeps short text untrimmed', () => {
    expect(passages('')).toEqual([])
    expect(passages(' \n ')).toEqual([])
    expect(passages('  hi  ')).toEqual(['  hi  '])
  })
})
