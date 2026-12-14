// A synthetic account in the shape the iOS and web clients write today: every
// entry type, a mixed typed and voice conversation of more than 50 messages
// with a call recording, two smaller chats, reports, encouragements, mirror
// inputs, facts and the fact extraction state. Every text is invented. The
// data key and the recovery code are the public test values of @argo/vault.

import {
  encryptLLM1,
  fromHex,
  importDek,
  sealField,
  wrapDekForRecoveryCode,
  type FieldEnvelope,
} from '../../../argo-vault/src/index.ts'
import { TEST_DEK_HEX, TEST_RECOVERY_CODE } from '../../../argo-vault/src/testing.ts'
import type { Counts } from '../../src/index.ts'
import { ts, type SeedData } from './backend.ts'

export { TEST_RECOVERY_CODE }

/** The test clock starts here. Everything seeded is at least 20 days older. */
export const T0 = Date.UTC(2026, 10, 1, 12, 0, 0)
const DAY = 24 * 3600 * 1000
const BASE = T0 - 30 * DAY

export interface SeedDoc {
  path: string
  id: string
  data: SeedData
}

export interface ExpectedChat {
  title: string
  /** In conversation order. */
  messages: { id: string; text: string }[]
}

export interface Seed {
  uid: string
  dek: CryptoKey
  docs: SeedDoc[]
  /** Reference to the plaintext of each media object. */
  media: Map<string, Uint8Array>
  /** Reference to the encrypted object as stored. */
  objects: Map<string, Uint8Array>
  entries: Map<string, { title: string; content: string }>
  chats: Map<string, ExpectedChat>
  counts: Counts
  /** Collection paths that hold this account's documents. */
  paths: string[]
}

export function testDek(): Promise<CryptoKey> {
  return importDek(fromHex(TEST_DEK_HEX))
}

function bytes(label: string, length: number): Uint8Array {
  const out = new Uint8Array(length)
  for (let i = 0; i < length; i++) out[i] = (label.charCodeAt(i % label.length) + i * 7) & 0xff
  return out
}

export interface SeedOptions {
  extraEntries?: number
  bigChatMessages?: number
}

export async function buildSeed(uid: string, options: SeedOptions = {}): Promise<Seed> {
  const dek = await testDek()
  const enc = (text: string, aad: string): Promise<FieldEnvelope> => sealField(dek, text, aad)
  const docs: SeedDoc[] = []
  const media = new Map<string, Uint8Array>()
  const entries = new Map<string, { title: string; content: string }>()
  const chats = new Map<string, ExpectedChat>()
  const key = (ref: string): string => `users/${uid}/${ref}`
  const addMedia = (ref: string, size: number): string => {
    media.set(ref, bytes(ref, size))
    return key(ref)
  }

  // --- users/{uid}
  docs.push({
    path: 'users',
    id: uid,
    data: {
      displayName: 'Synthetic Tester',
      email: 'synthetic@example.test',
      createdAt: ts(BASE - 100 * DAY),
      timezone: 'Europe/Warsaw',
      totalMinutesInApp: 321,
      stats: { streakCount: 4, maxStreakCount: 9, totalWords: 5120, goalDayWords: 200, promptsAnswered: 3 },
      storage: { audioBytes: 10, audioCount: 1, imageBytes: 20, imageCount: 2, videoBytes: 30, videoCount: 1 },
      entitlement: { plan: 'pro', expiresAt: ts(T0 + 300 * DAY) },
      consent: { aiDataSharing: true, at: ts(BASE) },
      zkKeyVersion: 1,
      wrappedKeys: { recovery: await wrapDekForRecoveryCode(fromHex(TEST_DEK_HEX), TEST_RECOVERY_CODE) },
      biography: await enc('I test journals for a living.', 'users.biography'),
      profileDetails: {
        goals: await enc('Ship the vault.', 'users.profileDetails.goals'),
        hobbies: await enc('Kites and maps.', 'users.profileDetails.hobbies'),
      },
      summaryConfig: { wordLength: 120, systemPrompt: 'Be brief and kind.' },
      dailyPrompt: {
        text: await enc('What did you notice today?', 'users.dailyPrompt.text'),
        date: ts(BASE + 2 * DAY),
        sourceEntryIds: ['j-text'],
        prompts: [
          { area: 'work', text: await enc('What moved forward?', 'users.dailyPrompt.prompts.text'), storyType: '' },
          { area: 'rest', text: await enc('Where did you slow down?', 'users.dailyPrompt.prompts.text'), storyType: 'memory' },
        ],
      },
    },
  })

  // --- journals
  const journal = async (
    id: string, type: string, title: string, content: string, at: number, extra: SeedData = {},
  ): Promise<void> => {
    entries.set(id, { title, content })
    docs.push({
      path: 'journals',
      id,
      data: {
        userId: uid,
        type,
        title: await enc(title, 'journals.title'),
        content: await enc(content, 'journals.content'),
        createdAt: ts(at, 123_456),
        updatedAt: ts(at + 60_000),
        media: [],
        vector: { status: 'indexed', chunkCount: 1, indexedAt: ts(at + 90_000) },
        wordCount: content.split(/\s+/).length,
        excludeFromShare: false,
        ...extra,
      },
    })
  }
  await journal('j-text', 'text', 'A typed morning', 'I wrote this one by hand on the keyboard.', BASE + 1 * DAY, {
    summary: { text: await enc('A calm typed entry.', 'journals.summary.text'), generatedAt: ts(BASE + 1 * DAY + 1000), model: 'model-a' },
    insights: { text: await enc('You like mornings.', 'journals.insights.text'), generatedAt: ts(BASE + 1 * DAY + 2000), model: 'model-a' },
    prompts: {
      items: [
        await enc('What made the morning calm?', 'journals.prompts.items.0'),
        await enc('What would you repeat?', 'journals.prompts.items.1'),
      ],
      generatedAt: ts(BASE + 1 * DAY + 3000),
      model: 'model-a',
    },
    cognitiveMap: {
      data: await enc('{"nodes":[],"edges":[]}', 'journals.cognitiveMap.data'),
      generatedAt: ts(BASE + 1 * DAY + 4000),
      model: 'model-b',
      version: 1,
    },
    // Rows written before prompt text was encrypted hold it as plaintext.
    promptText: 'What is on your mind?',
    contentEditedAt: ts(BASE + 1 * DAY + 30_000),
    editHistory: [{ editedAt: ts(BASE + 1 * DAY + 30_000), fields: ['content'] }],
    emotion: { source: 'report', scores: { calm: 0.8 }, top: [{ name: 'calm', score: 0.8 }], model: 'model-c', scoredAt: ts(BASE + 1 * DAY + 5000) },
    graphSourceIncarnation: '0b0b0b0b-0000-4000-8000-000000000001',
    graphSourceGeneration: 3,
  })
  await journal('j-voice', 'voice', 'A spoken note', 'This is the transcript of what I said.', BASE + 2 * DAY, {
    media: [{ s3Key: addMedia('journals/j-voice/audio-1111.m4a', 900), kind: 'audio', durationSec: 61.2 }],
    transcriptStatus: 'ready',
  })
  await journal('j-video', 'video', 'A short clip', 'Transcript of the clip.', BASE + 3 * DAY, {
    media: [{
      s3Key: addMedia('journals/j-video/video-2222.mp4', 2500), kind: 'video', durationSec: 12, width: 1080, height: 1920,
      thumbnailS3Key: addMedia('journals/j-video/image-3333.jpg', 300),
    }],
    transcriptStatus: 'ready',
    processingStatus: 'ready',
  })
  await journal('j-image', 'image', 'A photo of the harbour', 'Boats, and a gull.', BASE + 4 * DAY, {
    media: [{ s3Key: addMedia('journals/j-image/image-4444.jpg', 700), kind: 'image', width: 800, height: 600 }],
  })
  await journal('j-hand', 'hand', 'A page from the notebook', 'Recognized handwriting text.', BASE + 5 * DAY, {
    media: [{ s3Key: addMedia('journals/j-hand/image-5555.jpg', 650), kind: 'image', width: 1200, height: 1600 }],
    handwritingTranscription: { modelId: 'hand-model', promptId: 'hand-prompt-2' },
  })
  const extra = options.extraEntries ?? 7
  for (let i = 0; i < extra; i++) {
    const n = String(i).padStart(2, '0')
    await journal(`j-extra-${n}`, 'text', `Extra entry ${n}`, `Body of extra entry number ${n}.`, BASE + 6 * DAY + i * 3600_000)
  }

  // --- chats
  const chat = async (
    id: string, title: string, at: number, fields: SeedData,
    messages: { id: string; role: string; text: string; at: number; nanos?: number; extra?: SeedData }[],
  ): Promise<void> => {
    const last = messages[messages.length - 1]
    docs.push({
      path: 'chats',
      id,
      data: {
        userId: uid,
        kind: 'text',
        title: await enc(title, 'chats.title'),
        createdAt: ts(at),
        lastMessageAt: ts(last ? last.at : at),
        ...fields,
      },
    })
    for (const m of messages) {
      docs.push({
        path: `chats/${id}/messages`,
        id: m.id,
        data: { role: m.role, text: await enc(m.text, 'messages.text'), createdAt: ts(m.at, m.nanos ?? 0), ...(m.extra ?? {}) },
      })
    }
    chats.set(id, { title, messages: messages.map((m) => ({ id: m.id, text: m.text })) })
  }

  const bigCount = options.bigChatMessages ?? 65
  const typed = Math.min(40, bigCount)
  const big: Parameters<typeof chat>[4] = []
  const bigStart = BASE + 10 * DAY
  for (let i = 0; i < bigCount; i++) {
    const role = i % 2 === 0 ? 'user' : 'assistant'
    // Document IDs deliberately do not sort like time.
    const id = `m${String((i * 37) % 100).padStart(2, '0')}x${String(i).padStart(3, '0')}`
    const text = `${role} says message ${i} of the long conversation`
    const fields: SeedData = {}
    let at = bigStart + i * 1000
    let nanos = 0
    if (i === 11) {
      // Same millisecond as message 10, later inside it.
      at = bigStart + 10 * 1000
      nanos = 400_000
    }
    if (i === 10) nanos = 100_000
    if (i >= typed) fields.voiceSequence = i - typed
    if (role === 'assistant' && i < typed && i % 4 === 1) {
      fields.sources = [
        {
          journalId: 'j-text', type: 'text', date: '2026-10-03', score: 0.71,
          snippet: await enc(`snippet A for ${i}`, 'messages.sources.0.snippet'),
          title: await enc('A typed morning', 'messages.sources.0.title'),
        },
        {
          journalId: 'j-voice', type: 'voice', date: '2026-10-04', score: 0.64,
          snippet: await enc(`snippet B for ${i}`, 'messages.sources.1.snippet'),
          title: await enc('A spoken note', 'messages.sources.1.title'),
        },
      ]
    }
    if (role === 'assistant' && i % 10 === 3) {
      fields.modelUsage = await enc('{"textModelID":"model-a","textToSpeechVoiceIDs":[]}', 'messages.modelUsage')
    }
    if (i === 5) fields.promptDetails = await enc('{"system":"You are a journal companion."}', 'messages.promptDetails')
    if (i === 7) fields.promptDetailsExceededStorageLimit = true
    big.push({ id, role, text, at, nanos, extra: fields })
  }
  await chat('c-long', 'The long mixed conversation', bigStart - 1000, {
    vapiCallId: 'call-1',
    recordingPath: addMedia('voice/call-1.wav', 1800),
    recordingDurationSeconds: 75.5,
    rawTranscript: await enc('user: hello\nassistant: hello', 'chats.rawTranscript'),
    graphSourceIncarnation: '0b0b0b0b-0000-4000-8000-000000000002',
    graphSourceGeneration: 1,
  }, big)
  await chat('c-entry', 'About the typed morning', BASE + 12 * DAY, { journalId: 'j-text', journalTitle: 'A typed morning', mirrorId: 'mirror-7' }, [
    { id: 'e1', role: 'user', text: 'Tell me about that morning.', at: BASE + 12 * DAY + 1000 },
    { id: 'e2', role: 'assistant', text: 'It was calm.', at: BASE + 12 * DAY + 2000 },
    { id: 'e3', role: 'user', text: 'Thanks.', at: BASE + 12 * DAY + 3000 },
  ])
  await chat('c-interview', 'Life interview, childhood', BASE + 13 * DAY, {
    interviewId: 'life-1', interviewSection: 'childhood', interviewItem: 'q3', interviewSectionDone: false, localModelID: 'local-small',
  }, [
    { id: 'i1', role: 'assistant', text: 'Where did you grow up?', at: BASE + 13 * DAY + 1000 },
    { id: 'i2', role: 'user', text: 'By the sea.', at: BASE + 13 * DAY + 2000 },
  ])

  // --- reports, encouragements, mirror inputs
  for (const [n, day] of [[0, '2026-10-05'], [1, '2026-10-06']] as const) {
    docs.push({
      path: `dailyReports/${uid}/days`,
      id: `${day}_${BASE + (3 + n) * DAY}`,
      data: {
        date: day,
        findings: await enc(`Findings for ${day}`, 'dailyReports.findings'),
        question: await enc(`A question for ${day}`, 'dailyReports.question'),
        emotionSummary: await enc('Mostly calm', 'dailyReports.emotionSummary'),
        insights: await enc(`Insights for ${day}`, 'dailyReports.insights'),
        totalWords: 400 + n, wordsToday: 120, streakCount: 3 + n,
        emotions: [{ name: 'calm', score: 0.7 }],
        sourceEntryIds: ['j-text', 'j-voice'],
        model: 'model-a',
        generatedAt: ts(BASE + (3 + n) * DAY),
      },
    })
  }
  for (const n of [1, 2]) {
    docs.push({
      path: `dailyEncouragements/${uid}/messages`,
      id: `2026-10-0${4 + n}-morning`,
      data: {
        timeOfDay: 'morning',
        text: await enc(`Encouragement number ${n}`, 'dailyEncouragements.text'),
        createdAt: ts(BASE + (4 + n) * DAY),
        ...(n === 1 ? { deliveredAt: ts(BASE + (4 + n) * DAY + 3600_000) } : {}),
      },
    })
  }
  docs.push({
    path: `dailyEncouragements/${uid}/inputs`,
    id: '2026-10-05',
    data: {
      sources: await enc('[{"id":"j-text"}]', 'dailyEncouragementInputs.sources'),
      system: await enc('System prompt of the mirror', 'dailyEncouragementInputs.system'),
      user: await enc('User prompt of the mirror', 'dailyEncouragementInputs.user'),
      fallbackSlots: ['evening'],
      model: 'model-a',
      createdAt: ts(BASE + 5 * DAY),
    },
  })

  // --- facts
  for (const n of [1, 2, 3]) {
    docs.push({
      path: `userFacts/${uid}/facts`,
      id: `fact-${n}`,
      data: {
        category: await enc('preference', 'userFacts.category'),
        subject: await enc(`Subject ${n}`, 'userFacts.subject'),
        statement: await enc(`The user likes thing ${n}.`, 'userFacts.statement'),
        meta: await enc('{"v":1,"importance":2}', 'userFacts.meta'),
        ...(n === 2 ? { proposal: await enc('{"kind":"merge"}', 'userFacts.proposal') } : {}),
        status: 'active', origin: 'extracted', userAuthored: false, evidence: ['j-text'],
        firstObservedAt: ts(BASE + 6 * DAY), lastConfirmedAt: ts(BASE + 7 * DAY),
        createdAt: ts(BASE + 6 * DAY), updatedAt: ts(BASE + 7 * DAY),
        model: 'model-a', promptVersion: 4,
      },
    })
  }
  docs.push({
    path: `userFacts/${uid}/state`,
    id: 'extraction',
    data: { processed: ['j-text', 'j-voice'], failures: {}, skipped: [], learning: false, promptVersion: 4 },
  })

  const objects = new Map<string, Uint8Array>()
  for (const [ref, plain] of media) objects.set(ref, await encryptLLM1(dek, plain, 512))

  let messages = 0
  for (const c of chats.values()) messages += c.messages.length
  return {
    uid,
    dek,
    docs,
    media,
    objects,
    entries,
    chats,
    counts: {
      entry: entries.size, conversation: chats.size, message: messages,
      report: 5, memory: 3, state: 1, profile: 1, preferences: 1,
    },
    paths: [...new Set(docs.map((d) => d.path))],
  }
}

/** The expected order of the long conversation: by time, then by position inside the millisecond. */
export function sealedFor(dek: CryptoKey, text: string, aad: string): Promise<FieldEnvelope> {
  return sealField(dek, text, aad)
}
