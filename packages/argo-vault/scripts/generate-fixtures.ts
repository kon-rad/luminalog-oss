// Generates fixtures/v1: a complete small vault, a second vault that declares
// formatVersion 2, the test key material and expected.json.
//
//   npm run fixtures
//
// Everything is derived from fixed plaintext and a seeded test random source,
// so a second run writes the same bytes. The data key and recovery code are
// the public test values of the Argo recovery vectors; they protect nothing.

import { mkdir, rm, writeFile } from 'node:fs/promises'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'
import {
  chunkMapId,
  createVault,
  buildHeader,
  encodeJson,
  encryptLLM1,
  fromHex,
  HEADER_KEY,
  importDek,
  MemoryObjectStore,
  messagesBatchId,
  newObjectKey,
  randomUuid,
  seal,
  sha256Hex,
  utf8,
  wrapKey,
  type Attachment,
  type CommitInput,
  type Message,
  type RandomSource,
  type RecordDraft,
  type SealedField,
  type VaultSnapshot,
  type WrappedKeyEnvelope,
} from '../src/index.ts'
import { commitUnchecked, seededRandom, TEST_DEK_HEX, TEST_RECOVERY_CODE } from '../src/testing.ts'

export const FIXTURE_VAULT_ID = '0f6c9a0e-8f7b-4b6a-9e0c-1d2f3a4b5c6d'
export const FIXTURE_V2_VAULT_ID = '2b0d6a51-4c1e-4f7a-8a55-9e3c7d1f0a2b'
const T0 = 1765756800000 // 2025-12-15T00:00:00Z
const HOUR = 3_600_000

// Case 0 of the shared recovery vectors: the test data key wrapped under the
// KEK of the test recovery code by an existing client. Copied unchanged, so the
// fixture header carries a real legacy key slot.
const LEGACY_RECOVERY_SLOT: WrappedKeyEnvelope = {
  v: 1,
  iv: 'v4CWHXX62UFRccko',
  ct: 'AwwGZLvDIvpJieT6YJxLOi6v8DWqJt7aAyo6YkEiMjs=',
  tag: 'JmU2767kWPjTFLGEIfDjPw==',
}

interface ExpectedMedia {
  ref: string
  plaintextSha256: string
  plaintextBytes: number
  storedSha256: string
  storedBytes: number
  chunkSize: number
  recordedSha256: string | null
}

function synthetic(label: string, length: number): Uint8Array {
  const head = utf8(`ARGO-VAULT-FIXTURE ${label}\n`)
  const out = new Uint8Array(head.length + length)
  out.set(head, 0)
  for (let i = 0; i < length; i++) out[head.length + i] = (i * 7 + 3) & 0xff
  return out
}

export interface Fixtures {
  /** Path relative to fixtures/v1, to file bytes. */
  files: Map<string, Uint8Array>
  expected: Record<string, unknown>
}

export async function buildFixtures(): Promise<Fixtures> {
  const rng = seededRandom('argo-vault-fixtures-v1')
  const dekBytes = fromHex(TEST_DEK_HEX)
  const dek = await importDek(dekBytes)
  const store = new MemoryObjectStore()
  const media: ExpectedMedia[] = []
  const pendingObjects: { key: string; bytes: Uint8Array }[] = []

  const sealMap = async (plain: Record<string, string>, aadOf: (name: string) => string) => {
    const out: Record<string, SealedField> = {}
    for (const [name, text] of Object.entries(plain)) out[name] = await seal(dek, text, aadOf(name), rng)
    return out
  }
  const sealList = async (plain: string[], aadOf: (index: number) => string) => {
    const out: SealedField[] = []
    for (const [i, text] of plain.entries()) out.push(await seal(dek, text, aadOf(i), rng))
    return out
  }
  /** Encrypt a synthetic media file. `hashed` false models a legacy object with no recorded hash. */
  const addMedia = async (ref: string, label: string, length: number, chunkSize: number, hashed: boolean) => {
    const plain = synthetic(label, length)
    const bytes = await encryptLLM1(dek, plain, chunkSize, rng)
    pendingObjects.push({ key: ref, bytes })
    const storedSha256 = await sha256Hex(bytes)
    media.push({
      ref,
      plaintextSha256: await sha256Hex(plain),
      plaintextBytes: plain.length,
      storedSha256,
      storedBytes: bytes.length,
      chunkSize,
      recordedSha256: hashed ? storedSha256 : null,
    })
    return { ref, sha256: hashed ? storedSha256 : null, bytes: hashed ? bytes.length : null }
  }
  const attachment = (
    m: { ref: string; sha256: string | null; bytes: number | null },
    kind: string,
    extra: Partial<Attachment> = {},
  ): Attachment => ({
    role: 'original',
    kind,
    ref: m.ref,
    cipher: 'LLM1',
    sha256: m.sha256,
    bytes: m.bytes,
    durationSec: null,
    width: null,
    height: null,
    thumbnailRef: null,
    ...extra,
  })
  const takeObjects = () => pendingObjects.splice(0, pendingObjects.length)

  // --- Plaintext source of truth ---

  interface PlainEntrySource {
    id: string
    entryType: string
    createdAtMs: number
    updatedAtMs: number
    fields: Record<string, string>
    prompts: string[]
    wordCount: number
  }
  const entryAad = (name: string) => `journals.${name}`
  const entryRecord = async (
    e: PlainEntrySource,
    attachments: Attachment[],
    extra: Record<string, unknown> = {},
  ): Promise<RecordDraft> => ({
    t: 'entry',
    id: e.id,
    createdAtMs: e.createdAtMs,
    updatedAtMs: e.updatedAtMs,
    entryType: e.entryType,
    wordCount: e.wordCount,
    excludeFromShare: false,
    fields: await sealMap(e.fields, entryAad),
    prompts: await sealList(e.prompts, (i) => `journals.prompts.items.${i}`),
    meta: {
      summary: e.fields['summary.text'] ? { generatedAtMs: e.updatedAtMs, model: 'fixture-model' } : null,
      contentEditedAtMs: null,
      editHistory: [],
      emotion: null,
      handwritingTranscription: null,
      transcriptStatus: e.entryType === 'voice' || e.entryType === 'video' ? 'done' : null,
    },
    attachments,
    graph: { incarnation: `inc-${e.id}`, generation: 1 },
    links: [],
    ...extra,
  })

  const text1: PlainEntrySource = {
    id: 'entry-text',
    entryType: 'text',
    createdAtMs: T0 + 1 * HOUR,
    updatedAtMs: T0 + 1 * HOUR,
    fields: {
      title: 'Morning pages',
      content: 'First draft of the morning pages.\n\nTwo paragraphs, one accent: café.',
      'summary.text': 'A short reflective entry.',
      'insights.text': 'Writes most clearly before breakfast.',
    },
    prompts: ['What did you notice first today?', 'What would make today good?'],
    wordCount: 11,
  }
  const photo: PlainEntrySource = {
    id: 'entry-photo',
    entryType: 'photo',
    createdAtMs: T0 + 2 * HOUR,
    updatedAtMs: T0 + 2 * HOUR,
    fields: { title: 'Harbour at noon', content: 'A photo of the harbour.' },
    prompts: [],
    wordCount: 5,
  }
  const handwriting: PlainEntrySource = {
    id: 'entry-handwriting',
    entryType: 'handwriting',
    createdAtMs: T0 + 3 * HOUR,
    updatedAtMs: T0 + 3 * HOUR,
    fields: { title: 'Notebook page', content: 'Transcribed handwriting: keep the list short.' },
    prompts: [],
    wordCount: 6,
  }
  const video: PlainEntrySource = {
    id: 'entry-video',
    entryType: 'video',
    createdAtMs: T0 + 4 * HOUR,
    updatedAtMs: T0 + 4 * HOUR,
    fields: { title: 'Walk and talk', content: 'Transcript of a short video.' },
    prompts: [],
    wordCount: 5,
  }
  const voice1: PlainEntrySource = {
    id: 'entry-voice',
    entryType: 'voice',
    createdAtMs: T0 + 5 * HOUR,
    updatedAtMs: T0 + 5 * HOUR,
    fields: { title: 'Evening voice note', content: 'Transcript of the evening voice note.' },
    prompts: [],
    wordCount: 6,
  }
  const deleted: PlainEntrySource = {
    id: 'entry-deleted',
    entryType: 'text',
    createdAtMs: T0 + 6 * HOUR,
    updatedAtMs: T0 + 6 * HOUR,
    fields: { title: 'Deleted entry', content: 'This entry is deleted in revision 3 and must stay deleted.' },
    prompts: [],
    wordCount: 11,
  }
  const restored1: PlainEntrySource = {
    id: 'entry-restored',
    entryType: 'text',
    createdAtMs: T0 + 7 * HOUR,
    updatedAtMs: T0 + 7 * HOUR,
    fields: { title: 'Restored entry', content: 'Deleted in revision 3, restored by the user in revision 5.' },
    prompts: [],
    wordCount: 11,
  }

  // --- Vault and revision 1: a migration-style first commit ---

  const fakeDeviceKek = await crypto.subtle.importKey('raw', rng(32) as Uint8Array<ArrayBuffer>, 'AES-GCM', false, ['encrypt'])
  let snapshot: VaultSnapshot = await createVault(store, dek, {
    vaultId: FIXTURE_VAULT_ID,
    createdAtMs: T0,
    keySlots: { recovery: LEGACY_RECOVERY_SLOT, icloud: await wrapKey(fakeDeviceKek, dekBytes, rng) },
    rng,
  })
  const step = async (input: Omit<CommitInput, 'rng'>, skipTombstoneGuard = false) => {
    const result = await commitUnchecked(store, dek, snapshot, { ...input, rng }, { skipTombstoneGuard })
    if (result.status !== 'committed') throw new Error('Fixture commit conflicted')
    snapshot = result.snapshot
  }

  const photoImage = await addMedia(`journals/entry-photo/image-${randomUuid(rng)}.jpg`, 'photo original', 300, 1 << 20, false)
  const photoThumb = await addMedia(`journals/entry-photo/thumb-${randomUuid(rng)}.jpg`, 'photo thumbnail', 40, 1 << 20, false)
  const handwritingImage = await addMedia(newObjectKey(rng), 'handwriting page', 180, 1 << 20, true)
  const videoFile = await addMedia(newObjectKey(rng), 'video original, five chunks', 280, 64, true)
  const videoThumb = await addMedia(newObjectKey(rng), 'video thumbnail', 36, 1 << 20, true)
  const voiceAudio = await addMedia(`journals/entry-voice/audio-${randomUuid(rng)}.m4a`, 'voice original', 220, 1 << 20, false)

  const profilePlain = { biography: 'Fixture person. Likes harbours.', 'profileDetails.goals': 'Write every morning.' }
  const preferencesPlain = { 'dailyPrompt.text': 'What are you avoiding?' }
  const preferencesPrompts = ['Name one small win.', 'Who helped you today?']

  await step({
    operationId: 'op-0001-migration',
    deviceId: 'd-fixture-migrator',
    committedAtMs: T0 + 8 * HOUR,
    objects: takeObjects(),
    records: [
      await entryRecord(text1, []),
      await entryRecord(photo, [
        attachment(photoImage, 'image', { width: 1200, height: 800, thumbnailRef: photoThumb.ref, thumbnailSha256: null }),
      ]),
      await entryRecord(handwriting, [attachment(handwritingImage, 'image', { width: 900, height: 1200 })]),
      await entryRecord(video, [
        attachment(videoFile, 'video', {
          durationSec: 4.5,
          width: 1080,
          height: 1920,
          thumbnailRef: videoThumb.ref,
          thumbnailSha256: videoThumb.sha256,
        }),
      ]),
      await entryRecord(voice1, [attachment(voiceAudio, 'audio', { durationSec: 61.2 })]),
      await entryRecord(deleted, []),
      await entryRecord(restored1, []),
      {
        t: 'profile',
        id: 'profile',
        createdAtMs: T0,
        updatedAtMs: T0,
        fields: await sealMap(profilePlain, (name) => `users.${name}`),
        meta: {},
      },
      {
        t: 'preferences',
        id: 'preferences',
        createdAtMs: T0,
        updatedAtMs: T0,
        fields: await sealMap(preferencesPlain, (name) => `users.${name}`),
        lists: { 'dailyPrompt.prompts': await sealList(preferencesPrompts, () => 'users.dailyPrompt.prompts.text') },
        meta: { timezone: 'Asia/Tokyo', summaryConfig: { wordLength: 80, systemPrompt: null } },
      },
    ],
  })

  // --- Revision 2: a mixed typed and voice conversation, and the other record kinds ---

  const CONV = 'conv-mixed'
  const CALL = 'call-0001'
  interface PlainMessageSource {
    id: string
    author: string
    agentId: string | null
    atMs: number
    inputMode: string
    sessionId: string | null
    voiceSequence: number | null
    text: string
    sources: { journalId: string; type: string; date: string; score: number; snippet: string; title: string }[]
  }
  const plainMessages: PlainMessageSource[] = []
  for (let i = 0; i < 55; i++) {
    const inCall = i >= 20 && i < 30
    const user = i % 2 === 0
    plainMessages.push({
      id: `msg-${String(i).padStart(4, '0')}`,
      author: user ? 'user' : 'assistant',
      agentId: user ? null : 'mirror',
      atMs: T0 + 9 * HOUR + i * 60_000,
      inputMode: inCall ? 'voice' : 'typed',
      sessionId: inCall ? CALL : null,
      voiceSequence: inCall ? i - 20 : null,
      text: user ? `Fixture question ${i}: what about day ${i}?` : `Fixture answer ${i}.`,
      sources:
        i === 1
          ? [
              { journalId: 'entry-text', type: 'text', date: '2025-12-15', score: 0.71, snippet: 'First draft of the morning pages.', title: 'Morning pages' },
              { journalId: 'entry-voice', type: 'voice', date: '2025-12-15', score: 0.64, snippet: 'Transcript of the evening voice note.', title: 'Evening voice note' },
            ]
          : [],
    })
  }
  const messageRecord = async (m: PlainMessageSource): Promise<Message> => {
    const sources = []
    for (const [i, s] of m.sources.entries()) {
      sources.push({
        journalId: s.journalId,
        type: s.type,
        date: s.date,
        score: s.score,
        snippet: await seal(dek, s.snippet, `messages.sources.${i}.snippet`, rng),
        title: await seal(dek, s.title, `messages.sources.${i}.title`, rng),
      })
    }
    return {
      id: m.id,
      author: m.author,
      agentId: m.agentId,
      atMs: m.atMs,
      inputMode: m.inputMode,
      sessionId: m.sessionId,
      voiceSequence: m.voiceSequence,
      text: await seal(dek, m.text, 'messages.text', rng),
      sources,
      modelUsage: m.id === 'msg-0001' ? await seal(dek, '{"inputTokens":120,"outputTokens":18}', 'messages.modelUsage', rng) : null,
      promptDetails: null,
      attachments: [],
    }
  }
  const batchRecord = async (batch: number, from: number, to: number): Promise<RecordDraft> => {
    const messages: Message[] = []
    for (const m of plainMessages.slice(from, to)) messages.push(await messageRecord(m))
    return { t: 'messages', id: messagesBatchId(CONV, batch), conversationId: CONV, batch, messages }
  }
  const conversationPlain = { title: 'Planning the week', rawTranscript: 'user: fixture call transcript\nassistant: noted' }
  const recording = await addMedia(`voice/${CALL}.wav`, 'call recording', 260, 1 << 20, false)
  const conversationRecord = async (batchCount: number, updatedAtMs: number): Promise<RecordDraft> => ({
    t: 'conversation',
    id: CONV,
    createdAtMs: T0 + 9 * HOUR,
    updatedAtMs,
    kind: 'text',
    fields: await sealMap(conversationPlain, (name) => `chats.${name}`),
    journalId: 'entry-text',
    mirrorId: null,
    interview: null,
    localModelId: null,
    sessions: [
      {
        sessionId: CALL,
        mode: 'voice',
        startedAtMs: plainMessages[20]!.atMs,
        recording: { ref: recording.ref, cipher: 'LLM1', durationSec: 12.5, sha256: null, bytes: null },
      },
    ],
    batchCount,
  })
  const chunks = [
    { chunkIndex: 0, batch: 0, firstMessageId: 'msg-0000', lastMessageId: 'msg-0024' },
    { chunkIndex: 1, batch: 0, firstMessageId: 'msg-0025', lastMessageId: 'msg-0049' },
    { chunkIndex: 2, batch: 1, firstMessageId: 'msg-0050', lastMessageId: 'msg-0054' },
  ]

  const genericPlain: { t: 'report' | 'memory' | 'state' | 'collection'; id: string; kind?: string; aadPrefix: string; fields: Record<string, string>; meta: Record<string, unknown> }[] = [
    {
      t: 'report',
      id: 'report:daily:2025-12-15',
      kind: 'daily',
      aadPrefix: 'dailyReports.',
      fields: { insights: 'You wrote four entries.', findings: 'Mornings are productive.', question: 'What will you keep?', emotionSummary: 'Calm.' },
      meta: { date: '2025-12-15', totalWords: 44, wordsToday: 44, streakCount: 1, sourceEntryIds: ['entry-text', 'entry-voice'] },
    },
    {
      t: 'report',
      id: 'report:encouragement:enc-0001',
      kind: 'encouragement',
      aadPrefix: 'dailyEncouragements.',
      fields: { text: 'Keep the list short and start early.' },
      meta: { deliveredOn: '2025-12-15' },
    },
    {
      t: 'report',
      id: 'report:mirror-inputs:2025-12-15',
      kind: 'mirror-inputs',
      aadPrefix: 'dailyEncouragementInputs.',
      fields: { sources: '["entry-text"]', system: 'Fixture system text.', user: 'Fixture user text.' },
      meta: { dateKey: '2025-12-15' },
    },
    {
      t: 'memory',
      id: 'fact-0001',
      aadPrefix: 'userFacts.',
      fields: { category: 'habit', subject: 'writing', statement: 'Writes in the morning.' },
      meta: { status: 'accepted', origin: 'extraction', userAuthored: false },
    },
    { t: 'state', id: 'state:extraction', aadPrefix: '', fields: {}, meta: { processed: 3, failures: 0, skipped: 0, promptVersion: 2 } },
    {
      t: 'collection',
      id: 'collection-0001',
      aadPrefix: 'vault.v1.collection.',
      fields: { name: 'Harbour days' },
      meta: { itemIds: ['entry-photo', 'entry-video'] },
    },
  ]
  const genericRecords: RecordDraft[] = []
  for (const g of genericPlain) {
    genericRecords.push({
      t: g.t,
      id: g.id,
      ...(g.kind ? { kind: g.kind } : {}),
      createdAtMs: T0 + 10 * HOUR,
      updatedAtMs: T0 + 10 * HOUR,
      fields: await sealMap(g.fields, (name) => `${g.aadPrefix}${name}`),
      meta: g.meta,
    })
  }

  await step({
    operationId: 'op-0002',
    deviceId: 'd-fixture-web',
    committedAtMs: T0 + 11 * HOUR,
    objects: takeObjects(),
    records: [
      await conversationRecord(1, T0 + 10 * HOUR),
      await batchRecord(0, 0, 50),
      { t: 'chunkmap', id: chunkMapId(CONV), conversationId: CONV, chunkerVersion: 1, chunks: chunks.slice(0, 2) },
      ...genericRecords,
    ],
  })

  // --- Revision 3: an edit, a conflict sibling, two deletions ---

  const text2: PlainEntrySource = {
    ...text1,
    updatedAtMs: T0 + 12 * HOUR,
    fields: { ...text1.fields, title: 'Morning pages (edited)', content: 'Second draft of the morning pages, edited on another device.' },
    wordCount: 10,
  }
  const conflict: PlainEntrySource = {
    id: 'entry-text-conflict',
    entryType: 'text',
    createdAtMs: text1.createdAtMs,
    updatedAtMs: T0 + 12 * HOUR + 1000,
    fields: { title: 'Morning pages', content: 'A different edit made offline at the same time.' },
    prompts: [],
    wordCount: 9,
  }
  await step({
    operationId: 'op-0003',
    deviceId: 'd-fixture-ios',
    committedAtMs: T0 + 13 * HOUR,
    records: [
      await entryRecord(text2, [], { graph: { incarnation: 'inc-entry-text', generation: 2 } }),
      await entryRecord(conflict, [], { links: [{ rel: 'conflictOf', id: 'entry-text' }] }),
      { t: 'tombstone', id: deleted.id, itemType: 'entry', deletedAtMs: T0 + 12 * HOUR, releasedRefs: [] },
      { t: 'tombstone', id: restored1.id, itemType: 'entry', deletedAtMs: T0 + 12 * HOUR, releasedRefs: [] },
    ],
  })

  // --- Revision 4: checkpoint of revision 3, then the second message batch ---

  await step({
    operationId: 'op-0004',
    deviceId: 'd-fixture-web',
    committedAtMs: T0 + 14 * HOUR,
    checkpoint: true,
    records: [
      await conversationRecord(2, T0 + 14 * HOUR),
      await batchRecord(1, 50, 55),
      { t: 'chunkmap', id: chunkMapId(CONV), conversationId: CONV, chunkerVersion: 1, chunks },
    ],
  })

  // --- Revision 5: an explicit undelete, a write over a deletion that readers must ignore, an edit ---

  const restored2: PlainEntrySource = { ...restored1, updatedAtMs: T0 + 15 * HOUR }
  const zombie: PlainEntrySource = {
    ...deleted,
    updatedAtMs: T0 + 15 * HOUR,
    fields: { title: 'Deleted entry', content: 'A stale device wrote this after the deletion. Readers must ignore it.' },
  }
  const voice2: PlainEntrySource = {
    ...voice1,
    updatedAtMs: T0 + 15 * HOUR,
    fields: { ...voice1.fields, 'summary.text': 'A calm evening note.' },
  }
  await step(
    {
      operationId: 'op-0005',
      deviceId: 'd-fixture-ios',
      committedAtMs: T0 + 16 * HOUR,
      records: [
        await entryRecord(restored2, [], { undelete: true }),
        await entryRecord(zombie, []),
        await entryRecord(voice2, [attachment(voiceAudio, 'audio', { durationSec: 61.2 })]),
      ],
    },
    true,
  )

  // --- A second vault that declares formatVersion 2 but keeps the v1 layout ---

  const rng2 = seededRandom('argo-vault-fixtures-v1-format-2')
  const store2 = new MemoryObjectStore()
  const header2 = await buildHeader(
    dek,
    { vaultId: FIXTURE_V2_VAULT_ID, createdAtMs: T0, keySlots: { recovery: LEGACY_RECOVERY_SLOT } },
    rng2,
  )
  header2.formatVersion = 2
  await store2.put(HEADER_KEY, encodeJson(header2), { ifNoneMatch: '*' })
  const futurePlain = { title: 'From a newer client', content: 'Written by format version 2.' }
  const v2 = await commitUnchecked(
    store2,
    dek,
    { header: header2, readOnly: true, revision: 0, storageGeneration: 0, pointer: null, pointerEtag: null, manifest: null, state: { latest: new Map(), ignored: [] } },
    {
      operationId: 'op-0001',
      deviceId: 'd-fixture-future',
      committedAtMs: T0 + HOUR,
      rng: rng2,
      records: [
        {
          t: 'entry',
          id: 'entry-future',
          createdAtMs: T0,
          updatedAtMs: T0,
          entryType: 'text',
          wordCount: 5,
          excludeFromShare: false,
          fields: {
            title: await seal(dek, futurePlain.title, 'journals.title', rng2),
            content: await seal(dek, futurePlain.content, 'journals.content', rng2),
          },
          prompts: [],
          meta: {},
          attachments: [],
          graph: null,
          links: [],
        },
      ],
    },
    { formatVersion: 2 },
  )
  if (v2.status !== 'committed') throw new Error('Fixture commit conflicted')

  // --- expected.json, built from the plaintext above, never by decrypting ---

  const expectedEntry = (e: PlainEntrySource, rev: number, attachmentRefs: string[], links: unknown[] = []) => ({
    id: e.id,
    rev,
    entryType: e.entryType,
    createdAtMs: e.createdAtMs,
    updatedAtMs: e.updatedAtMs,
    fields: e.fields,
    prompts: e.prompts,
    attachmentRefs,
    links,
  })
  const expected = {
    note: 'Expected plaintext of fixtures/v1/main. Generated by scripts/generate-fixtures.ts. Test data only.',
    vault: {
      dir: 'main',
      vaultId: FIXTURE_VAULT_ID,
      formatVersion: 1,
      storageGeneration: 1,
      revision: 5,
      counts: snapshot.manifest!.counts,
      checkpointRevision: 3,
      listedSegmentRevisions: [4, 5],
      manifestSha256: snapshot.pointer!.manifestSha256,
    },
    entriesNewestFirst: [
      expectedEntry(restored2, 5, []),
      expectedEntry(voice2, 5, [voiceAudio.ref]),
      expectedEntry(video, 1, [videoFile.ref, videoThumb.ref]),
      expectedEntry(handwriting, 1, [handwritingImage.ref]),
      expectedEntry(photo, 1, [photoImage.ref, photoThumb.ref]),
      expectedEntry(text2, 3, []),
      expectedEntry(conflict, 3, [], [{ rel: 'conflictOf', id: 'entry-text' }]),
    ],
    conversations: [
      {
        id: CONV,
        rev: 4,
        kind: 'text',
        fields: conversationPlain,
        batchCount: 2,
        batchSizes: [50, 5],
        sessions: [{ sessionId: CALL, mode: 'voice', recordingRef: recording.ref }],
        messagesInOrder: plainMessages.map((m) => ({
          id: m.id,
          author: m.author,
          agentId: m.agentId,
          atMs: m.atMs,
          inputMode: m.inputMode,
          sessionId: m.sessionId,
          text: m.text,
          sources: m.sources.map((s) => ({ journalId: s.journalId, snippet: s.snippet, title: s.title })),
        })),
        chunkMap: chunks,
      },
    ],
    otherRecords: [
      { t: 'profile', id: 'profile', fields: profilePlain, lists: {} },
      { t: 'preferences', id: 'preferences', fields: preferencesPlain, lists: { 'dailyPrompt.prompts': preferencesPrompts } },
      ...genericPlain.map((g) => ({ t: g.t, id: g.id, kind: g.kind ?? null, fields: g.fields, lists: {} })),
    ],
    tombstones: [{ id: deleted.id, itemType: 'entry', rev: 3 }],
    ignoredRecords: [{ id: deleted.id, rev: 5, t: 'entry', reason: 'tombstoned' }],
    undeleted: [{ id: restored1.id, deletedAtRev: 3, restoredAtRev: 5 }],
    conflictSiblings: [{ id: conflict.id, conflictOf: 'entry-text' }],
    media,
    legacy: {
      keySlot: 'vault.json keySlots.recovery is case 0 of the Argo recovery vectors, copied unchanged',
      unhashedRefs: media.filter((m) => m.recordedSha256 === null).map((m) => m.ref),
    },
    formatVersion2: {
      dir: 'format-v2',
      vaultId: FIXTURE_V2_VAULT_ID,
      formatVersion: 2,
      revision: 1,
      expect: 'A version 1 reader opens it read-only and refuses to commit before any write.',
      entries: [{ id: 'entry-future', fields: futurePlain }],
    },
  }

  const files = new Map<string, Uint8Array>()
  for (const [dir, s] of [['main', store], ['format-v2', store2]] as const) {
    for (const key of await s.list('')) files.set(`${dir}/${key}`, (await s.get(key))!.bytes)
  }
  files.set(
    'keys.json',
    encodeJson({
      note: 'TEST KEY MATERIAL. Public values from the Argo recovery vectors. They protect nothing and must never be used for real data.',
      dekHex: TEST_DEK_HEX,
      recoveryCode: TEST_RECOVERY_CODE,
    }),
  )
  files.set('expected.json', encodeJson(expected))
  return { files, expected }
}

async function main(): Promise<void> {
  const out = resolve(dirname(fileURLToPath(import.meta.url)), '..', 'fixtures', 'v1')
  const { files } = await buildFixtures()
  await rm(out, { recursive: true, force: true })
  for (const [relative, bytes] of files) {
    const full = join(out, ...relative.split('/'))
    await mkdir(dirname(full), { recursive: true })
    await writeFile(full, bytes)
  }
  console.log(`wrote ${files.size} files to ${out}`)
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  await main()
}
