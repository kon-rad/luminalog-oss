// Client-side passage extraction. A search hit names an entry and a chunk
// index; the unlocked browser rebuilds the passage from the decrypted entry
// with the same rule the index was built with.

/** JournalChunker v1: 600 graphemes per chunk, 100 overlapping. */
export function passages(content: string): string[] {
  if (!content.trim()) return []
  const chars = typeof Intl.Segmenter === 'function'
    ? Array.from(new Intl.Segmenter().segment(content), part => part.segment)
    : Array.from(content)
  const chunks: string[] = []
  for (let i = 0; i < chars.length; i += 500) {
    chunks.push(chars.slice(i, i + 600).join(''))
    if (i + 600 >= chars.length) break
  }
  return chunks
}
