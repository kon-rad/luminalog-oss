import { describe, expect, it } from 'vitest'
import { selectFfmpegPath } from './audioExtractor'

describe('FFmpeg selection', () => {
  it('honors an explicit operator override', () => {
    expect(selectFfmpegPath('/configured/ffmpeg', null)).toBe('/configured/ffmpeg')
  })
  it('uses an executable bundle when available', () => {
    expect(selectFfmpegPath(undefined, process.execPath)).toBe(process.execPath)
  })
  it('falls back to the system executable when the bundle is absent', () => {
    expect(selectFfmpegPath(undefined, '/definitely-missing/ffmpeg')).toBe('ffmpeg')
    expect(selectFfmpegPath(undefined, null)).toBe('ffmpeg')
  })
})
