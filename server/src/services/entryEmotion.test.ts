import { vi, describe, it, expect, beforeEach } from 'vitest'
import admin from 'firebase-admin'

const flags = vi.hoisted(() => ({ EMOTION_DETECTION_ENABLED: true }))
vi.mock('../featureFlags', () => flags)

const scoreText = vi.fn()
const scoreAudio = vi.fn()
vi.mock('./humeService', () => ({
  scoreText: (...a: any[]) => scoreText(...a),
  scoreAudio: (...a: any[]) => scoreAudio(...a),
  topN: (s: Record<string, number>, n: number) =>
    Object.entries(s).map(([name, score]) => ({ name, score })).sort((a, b) => b.score - a.score).slice(0, n),
}))
const update = vi.fn()
const registryUpdate = vi.fn()
const registrySet = vi.fn()
let mockJournalData: any = { userId: 'u' }
let mockRegistryData: any = { incarnation: '11111111-1111-4111-8111-111111111111', generation: 1, deleted: false }

function makeRef(path: string): any {
  return {
    path,
    get: () => {
      if (path.startsWith('journals/')) {
        return Promise.resolve({ exists: mockJournalData != null, data: () => mockJournalData })
      }
      if (path.includes('/graphSourceRegistry/')) {
        return Promise.resolve({ exists: mockRegistryData != null, data: () => mockRegistryData })
      }
      return Promise.resolve({ exists: false, data: () => undefined })
    },
    collection: (sub: string) => ({
      doc: (subId: string) => makeRef(`${path}/${sub}/${subId}`),
    }),
  }
}

vi.mock('../middleware/firebaseAuth', () => ({
  db: {
    collection: (name: string) => ({
      doc: (id: string) => makeRef(`${name}/${id}`),
    }),
    runTransaction: async (fn: any) => {
      const tx = {
        get: (ref: any) => ref.get(),
        update: (ref: any, data: any) => {
          if (ref.path.includes('/graphSourceRegistry/')) registryUpdate(ref.path, data)
          else update(data)
        },
        set: (ref: any, data: any) => {
          if (ref.path.includes('/graphSourceRegistry/')) registrySet(ref.path, data)
        },
      }
      return fn(tx)
    },
  },
}))
vi.mock('./s3', () => ({}))

import { scoreEntryEmotion } from './entryEmotion'

const baseArgs = () => ({
  uid: 'u', journalId: 'j', content: 'I felt calm and happy today.',
  data: { media: [] } as any,
  downloadAudio: vi.fn(),
})

beforeEach(() => {
  flags.EMOTION_DETECTION_ENABLED = true
  scoreText.mockReset()
  scoreAudio.mockReset()
  update.mockReset()
  registryUpdate.mockReset()
  registrySet.mockReset()
  mockJournalData = { userId: 'u' }
  mockRegistryData = { incarnation: '11111111-1111-4111-8111-111111111111', generation: 1, deleted: false }
})

describe('scoreEntryEmotion', () => {
  it('skips scoring, audio download and writes with the flag off', async () => {
    flags.EMOTION_DETECTION_ENABLED = false
    const args = baseArgs()
    args.data = { media: [{ kind: 'audio' }] }
    await scoreEntryEmotion(args)
    expect(args.downloadAudio).not.toHaveBeenCalled()
    expect(scoreText).not.toHaveBeenCalled()
    expect(scoreAudio).not.toHaveBeenCalled()
    expect(update).not.toHaveBeenCalled()
  })

  it('writes a text-source emotion when there is no media', async () => {
    scoreText.mockResolvedValue({ scores: { Joy: 0.8, Calmness: 0.6 }, top: [] })
    await scoreEntryEmotion(baseArgs())
    expect(scoreAudio).not.toHaveBeenCalled()
    const payload = (update.mock.calls as any[][])[0][0]
    expect(payload.graphSourceGeneration.isEqual(admin.firestore.FieldValue.increment(1))).toBe(true)
    expect(registryUpdate).toHaveBeenCalledTimes(1)
    expect(registryUpdate.mock.calls[0][0]).toBe('userFacts/u/graphSourceRegistry/journal_j')
    expect(registryUpdate.mock.calls[0][1].generation.isEqual(admin.firestore.FieldValue.increment(1))).toBe(true)
    expect(payload.emotion.source).toBe('text')
    expect(payload.emotion.scores.Joy).toBe(0.8)
    expect(payload.emotion.top[0]).toEqual({ name: 'Joy', score: 0.8 })
  })

  it('uses an atomic increment on each journal update', async () => {
    scoreText.mockResolvedValue({ scores: { Joy: 0.8 }, top: [] })
    await scoreEntryEmotion(baseArgs())
    await scoreEntryEmotion(baseArgs())
    const first = (update.mock.calls as any[][])[0][0].graphSourceGeneration
    const second = (update.mock.calls as any[][])[1][0].graphSourceGeneration
    expect(first.isEqual(admin.firestore.FieldValue.increment(1))).toBe(true)
    expect(second.isEqual(admin.firestore.FieldValue.increment(1))).toBe(true)
  })

  it('merges audio prosody for voice entries', async () => {
    scoreText.mockResolvedValue({ scores: { Joy: 0.4 }, top: [] })
    scoreAudio.mockResolvedValue({ scores: { Calmness: 0.9 }, top: [] })
    const args = baseArgs()
    args.data = { media: [{ s3Key: 'k', kind: 'audio' }] }
    args.downloadAudio = vi.fn(async () => Buffer.from('x'))
    await scoreEntryEmotion(args)
    const payload = (update.mock.calls as any[][])[0][0]
    expect(payload.emotion.source).toBe('text+audio')
    expect(payload.emotion.scores.Calmness).toBe(0.9)
  })

  it('does not write and never throws when scoring yields nothing', async () => {
    scoreText.mockResolvedValue(null)
    await expect(scoreEntryEmotion(baseArgs())).resolves.toBeUndefined()
    expect(update).not.toHaveBeenCalled()
  })

  it('skips when emotion already present and not forced', async () => {
    const args = baseArgs(); args.data = { media: [], emotion: { source: 'text' } }
    await scoreEntryEmotion(args)
    expect(scoreText).not.toHaveBeenCalled()
    expect(update).not.toHaveBeenCalled()
  })

  it('scores audio-only when text yields nothing', async () => {
    scoreText.mockResolvedValue(null)
    scoreAudio.mockResolvedValue({ scores: { Calmness: 0.7 }, top: [] })
    const args = baseArgs()
    args.data = { media: [{ s3Key: 'k', kind: 'audio' }] }
    args.downloadAudio = vi.fn(async () => Buffer.from('x'))
    await scoreEntryEmotion(args)
    const payload = (update.mock.calls as any[][])[0][0]
    expect(payload.emotion.source).toBe('audio')
    expect(payload.emotion.scores.Calmness).toBe(0.7)
  })

  it('averages overlapping emotion keys across text and audio', async () => {
    scoreText.mockResolvedValue({ scores: { Joy: 0.4 }, top: [] })
    scoreAudio.mockResolvedValue({ scores: { Joy: 0.8 }, top: [] })
    const args = baseArgs()
    args.data = { media: [{ s3Key: 'k', kind: 'video' }] }
    args.downloadAudio = vi.fn(async () => Buffer.from('x'))
    await scoreEntryEmotion(args)
    const payload = (update.mock.calls as any[][])[0][0]
    expect(payload.emotion.scores.Joy).toBeCloseTo(0.6)
  })

  it('re-scores when force is true even if emotion already present', async () => {
    scoreText.mockResolvedValue({ scores: { Joy: 0.5 }, top: [] })
    const args = baseArgs()
    args.data = { media: [], emotion: { source: 'text' } }
    ;(args as any).force = true
    await scoreEntryEmotion(args)
    expect(scoreText).toHaveBeenCalled()
    expect(update).toHaveBeenCalledTimes(1)
  })

  it('initializes incarnation and registry when a legacy journal has no registry doc', async () => {
    mockRegistryData = null
    mockJournalData = { userId: 'u', graphSourceGeneration: 2 }
    scoreText.mockResolvedValue({ scores: { Joy: 0.7 }, top: [] })
    await scoreEntryEmotion(baseArgs())
    const payload = (update.mock.calls as any[][])[0][0]
    expect(payload.graphSourceGeneration).toBe(3)
    expect(payload.graphSourceIncarnation).toMatch(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/)
    expect(registrySet).toHaveBeenCalledWith(
      'userFacts/u/graphSourceRegistry/journal_j',
      { incarnation: payload.graphSourceIncarnation, generation: 3, deleted: false },
    )
  })
})
