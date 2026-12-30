/**
 * Incremental sentence chunker for streaming LLM replies into hosted Kokoro TTS.
 * Emits natural spoken phrases as soon as sentence boundaries arrive so audio
 * synthesis and avatar lip-sync start before the full reply finishes streaming.
 */

const MIN_CHUNK_CHARS = 24
const SOFT_MAX_CHARS = 260
const HARD_MAX_CHARS = 380

const ABBREVIATIONS = /\b(?:Mr|Mrs|Ms|Dr|Prof|Sr|Jr|St|vs|etc|e\.g|i\.e|Fig|No|Vol)\.\s*$/i

/** Strips Markdown syntax and stage brackets into clean speakable prose. */
export function sanitizeForSpeech(text: string): string {
  return text
    .replace(/```[\s\S]*?```/g, ' ')
    .replace(/`([^`]+)`/g, '$1')
    .replace(/!\[[^\]]*\]\([^)]*\)/g, '')
    .replace(/\[([^\]]+)\]\([^)]*\)/g, '$1')
    .replace(/(^|\s)[#>*_~]+(?=\S)/gm, '$1')
    .replace(/(\S)[*_~]+(?=\s|$|[.,!?;:])/g, '$1')
    .replace(/\s+/g, ' ')
    .trim()
}

function findSentenceBreak(buf: string): number {
  const len = buf.length
  for (let i = 0; i < len; i++) {
    const ch = buf[i]
    if (ch === '\n') {
      if (i + 1 >= MIN_CHUNK_CHARS) return i + 1
      continue
    }
    if (ch === '.' || ch === '!' || ch === '?' || ch === '…') {
      const next = buf[i + 1]
      // Wait for trailing whitespace, quote, or closing punctuation so decimals
      // and ellipses do not cut mid-token.
      if (next !== undefined && !/[\s"')\]»”]/.test(next)) continue
      let end = i + 1
      while (end < len && /["')\]»”.!?…]/.test(buf[end])) end++
      if (end < len && !/\s/.test(buf[end])) continue
      const candidate = buf.slice(0, end)
      if (ch === '.' && ABBREVIATIONS.test(candidate)) continue
      if (candidate.trim().length >= MIN_CHUNK_CHARS) return end
    }
  }
  return -1
}

function findClauseBreak(buf: string, limit: number): number {
  const slice = buf.slice(0, limit)
  for (let i = slice.length - 1; i >= MIN_CHUNK_CHARS; i--) {
    const ch = slice[i]
    if ((ch === ',' || ch === ';' || ch === ':') && (i + 1 === slice.length || /\s/.test(slice[i + 1]))) {
      return i + 1
    }
  }
  const space = slice.lastIndexOf(' ')
  if (space >= MIN_CHUNK_CHARS) return space + 1
  return limit
}

export class SentenceChunker {
  private buffer = ''

  /** Feed a raw text delta and return zero or more complete speakable chunks. */
  push(delta: string): string[] {
    if (!delta) return []
    this.buffer += delta
    const out: string[] = []
    while (this.buffer.length > 0) {
      const breakIdx = findSentenceBreak(this.buffer)
      if (breakIdx > 0) {
        const raw = this.buffer.slice(0, breakIdx)
        this.buffer = this.buffer.slice(breakIdx).trimStart()
        this.emitClean(raw, out)
        continue
      }
      if (this.buffer.length >= HARD_MAX_CHARS) {
        const cut = findClauseBreak(this.buffer, SOFT_MAX_CHARS)
        const raw = this.buffer.slice(0, cut)
        this.buffer = this.buffer.slice(cut).trimStart()
        this.emitClean(raw, out)
        continue
      }
      break
    }
    return out
  }

  /** Flush any remaining buffered text once the stream completes. */
  flush(): string[] {
    const rest = this.buffer
    this.buffer = ''
    const out: string[] = []
    this.emitClean(rest, out)
    return out
  }

  reset(): void {
    this.buffer = ''
  }

  private emitClean(raw: string, out: string[]): void {
    const cleaned = sanitizeForSpeech(raw)
    if (!cleaned) return
    if (cleaned.length <= HARD_MAX_CHARS) {
      out.push(cleaned)
      return
    }
    let remaining = cleaned
    while (remaining.length > HARD_MAX_CHARS) {
      const cut = findClauseBreak(remaining, SOFT_MAX_CHARS)
      const piece = remaining.slice(0, cut).trim()
      if (piece) out.push(piece)
      remaining = remaining.slice(cut).trimStart()
    }
    if (remaining) out.push(remaining)
  }
}
