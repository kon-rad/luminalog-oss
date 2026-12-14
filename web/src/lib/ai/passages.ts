// Client-side chunking, a port of the iOS `JournalChunker` (version 1). The
// same function runs when an entry is indexed (the chunks the server embeds)
// and when a search hit is resolved (`chunks[chunkIndex]` of the decrypted
// entry), so both clients must cut identical text at identical boundaries.
// No offsets are stored anywhere.

/** Mirrors the server's `CHUNKER_VERSION` and iOS `JournalChunker.version`. */
export const CHUNKER_VERSION = 1
/** Entries at or under this many graphemes are one chunk. */
export const SHORT_THRESHOLD = 500
/** Graphemes per chunk when a longer entry is split. */
export const CHUNK_SIZE = 600
/** Graphemes shared between adjacent chunks. */
export const CHUNK_OVERLAP = 100

/** True when this browser can count grapheme clusters the way iOS does.
 * Without it, text with emoji or combining marks would be cut elsewhere. */
export function canChunkLikeIOS(): boolean {
  return typeof Intl !== 'undefined' && typeof Intl.Segmenter === 'function'
}

/**
 * Split `content` into ordered chunks. Empty or whitespace-only text gives no
 * chunks, short text gives `[content]` untrimmed, longer text slides a
 * 600-grapheme window forward 500 at a time. Units are extended grapheme
 * clusters, as in Swift's `Array(content)`.
 */
export function passages(content: string): string[] {
  if (!content.trim()) return []
  const chars = canChunkLikeIOS()
    ? Array.from(new Intl.Segmenter(undefined, { granularity: 'grapheme' }).segment(content), part => part.segment)
    : Array.from(content)
  if (chars.length <= SHORT_THRESHOLD) return [content]
  const step = CHUNK_SIZE - CHUNK_OVERLAP
  const chunks: string[] = []
  for (let start = 0; start < chars.length; start += step) {
    const end = Math.min(start + CHUNK_SIZE, chars.length)
    chunks.push(chars.slice(start, end).join(''))
    if (end === chars.length) break
  }
  return chunks
}
