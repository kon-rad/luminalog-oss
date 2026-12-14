// The Vapi routes for an account whose journal is on the vault. The Firestore
// behaviour of the same routes is covered, unchanged, by vapi.test.ts.
import { vi, describe, it, expect, beforeEach, afterEach } from 'vitest'

vi.mock('../config', () => ({
  config: {
    NODE_ENV: 'production',
    PORT: '3200',
    VAPI_PUBLIC_KEY: 'pk_test',
    VAPI_ASSISTANT_ID: 'asst_test',
    VAPI_WEBHOOK_SECRET: 'secret_test',
    VOICE_AI_PROVIDER: 'together',
  },
}))
// Every Firestore entry point is a spy: a vault account must reach none of them.
const firestore = vi.hoisted(() => ({
  collection: vi.fn(),
  getAll: vi.fn(),
  runTransaction: vi.fn(),
}))
vi.mock('../middleware/firebaseAuth', () => ({
  firebaseAuth: (_req: any, _res: any, next: any) => next(),
  db: firestore,
}))
vi.mock('../services/prompts', () => ({ PROMPTS: { voiceChat: vi.fn(() => 'VOICE_SYSTEM_PROMPT') } }))
vi.mock('../services/ragStore', () => ({ searchChunks: vi.fn(async () => [{ entryId: 'j1' }]) }))
vi.mock('../services/aiClient', () => ({
  chatCompletion: vi.fn(),
  resolveVoiceProvider: vi.fn(() => ({ name: 'together', baseUrl: 'http://localhost/v1', apiKey: 'k', chatModel: 'm', embeddingModel: 'e' })),
}))
vi.mock('../services/voiceRecordingStore', () => ({
  stageRecording: vi.fn(),
  deleteStaging: vi.fn(),
}))
vi.mock('../services/voiceRecordingPointers', () => ({
  isCallId: (v: unknown) => typeof v === 'string' && /^[A-Za-z0-9_-]{1,128}$/.test(v),
  writeRecordingPointer: vi.fn(),
  listRecordingPointers: vi.fn(),
  deleteRecordingPointer: vi.fn(),
}))

import {
  callConfigHandler,
  llmProxyHandler,
  parseWebhookMessage,
  pendingRecordingsHandler,
  recordingFinalizeHandler,
  webhookHandler,
} from './vapi'
import { PROMPTS } from '../services/prompts'
import { searchChunks } from '../services/ragStore'
import { chatCompletion } from '../services/aiClient'
import { stageRecording, deleteStaging } from '../services/voiceRecordingStore'
import { deleteRecordingPointer, listRecordingPointers, writeRecordingPointer } from '../services/voiceRecordingPointers'
import { _clearAllSessions, getSession } from '../services/voiceCallSessions'
import { _setVaultCatalogForTests } from '../services/vault/accountBackend'
import { MemoryCatalogStore } from '../services/vault/catalogStore.memory'
import { commitItems, unreachableCatalog, vaultStoreWith } from '../services/vault/vaultFixture'

const uid = 'vault-user'
const chatId = 'chat-v1'
const dek = Buffer.alloc(32, 4).toString('base64')
let store: MemoryCatalogStore

function mockRes() {
  const res: any = { statusCode: 200, headersSent: false, writes: [] as string[] }
  res.status = vi.fn((c: number) => { res.statusCode = c; return res })
  res.json = vi.fn((b: any) => { res.body = b; return res })
  res.set = vi.fn(() => res)
  res.setHeader = vi.fn(() => res)
  res.flushHeaders = vi.fn(() => { res.headersSent = true })
  res.write = vi.fn((c: any) => { res.writes.push(Buffer.isBuffer(c) ? c.toString('utf8') : String(c)); return true })
  res.end = vi.fn(() => { res.ended = true; return res })
  return res
}

function sseResponse(content: string): Response {
  return new Response(`data: ${JSON.stringify({ choices: [{ delta: { content } }] })}\n\ndata: [DONE]\n\n`, { status: 200 })
}

function expectNoFirestore() {
  expect(firestore.collection).not.toHaveBeenCalled()
  expect(firestore.getAll).not.toHaveBeenCalled()
  expect(firestore.runTransaction).not.toHaveBeenCalled()
}

function endOfCall(metadata: Record<string, unknown>, callId: string | undefined = 'call_1') {
  return {
    query: { secret: 'secret_test' }, headers: {},
    body: { message: { type: 'end-of-call-report', durationSeconds: 42,
      call: { id: callId, metadata },
      artifact: { recordingUrl: 'http://localhost/x.wav' } } },
  } as any
}

beforeEach(async () => {
  vi.clearAllMocks()
  _clearAllSessions()
  vi.spyOn(console, 'error').mockImplementation(() => undefined)
  vi.spyOn(console, 'log').mockImplementation(() => undefined)
  store = await vaultStoreWith(uid, [
    { itemId: chatId, createdAtMs: 111 },
    { itemId: 'chat-local', flags: { localModel: true } },
  ])
  _setVaultCatalogForTests(() => store)
  ;(chatCompletion as any).mockResolvedValue(sseResponse('Hello there'))
})
afterEach(() => {
  _setVaultCatalogForTests()
  vi.restoreAllMocks()
})

describe('vapi call-config, vault account', () => {
  it('authorizes from the catalog, names the owner in the metadata and reads no Firestore', async () => {
    const res = mockRes()
    await callConfigHandler({ uid, body: { chatId, name: 'Ada', ragContext: 'CLIENT PASSAGES' } } as any, res)
    expect(res.statusCode).toBe(200)
    expect(res.body.assistantOverrides.metadata).toEqual({ chatId, vaultUid: uid })
    // No DEK sent: the client-built context is baked into the prompt, as before.
    expect(vi.mocked(PROMPTS.voiceChat).mock.calls[0][3]).toBe('CLIENT PASSAGES')
    expectNoFirestore()
  })

  it.each([
    ['flagged for a local model', 'chat-local'],
    ['unknown to the catalog', 'chat-unknown'],
  ])('refuses a conversation that is %s', async (_, id) => {
    const res = mockRes()
    await callConfigHandler({ uid, body: { chatId: id, dek } } as any, res)
    expect(res.statusCode).toBe(403)
    expect(res.body.assistantOverrides).toBeUndefined()
    expectNoFirestore()
  })

  it('refuses when the catalog is unreachable, without a Firestore fallback', async () => {
    _setVaultCatalogForTests(() => unreachableCatalog().store)
    firestore.getAll.mockResolvedValue([{ data: () => ({ userId: uid }), createTime: { seconds: 1, nanoseconds: 0 } }])
    const res = mockRes()
    await callConfigHandler({ uid, body: { chatId, dek } } as any, res)
    expect(res.statusCode).toBe(403)
    expectNoFirestore()
  })

  it('does not keep the key the client sent: the session holds the client passages instead', async () => {
    const res = mockRes()
    await callConfigHandler({ uid, body: { chatId, dek, ragContext: 'CLIENT PASSAGES' } } as any, res)
    const token = res.body.assistantOverrides.model.url.split('/llm/')[1].split('/')[0]
    const session = getSession(token)!
    expect(session.dek.length).toBe(0)
    expect(session.ragContext).toBe('CLIENT PASSAGES')
    expect(session.chatCreatedAt).toBe('vault:111')
    expect(res.body.assistantOverrides.variableValues).toBeUndefined()
  })
})

describe('vapi /llm proxy, vault account', () => {
  async function startCall(body: Record<string, unknown> = {}) {
    const res = mockRes()
    await callConfigHandler({ uid, body: { chatId, dek, ragContext: 'CLIENT PASSAGES', ...body } } as any, res)
    return res.body.assistantOverrides.model.url.split('/llm/')[1].split('/')[0] as string
  }
  const turn = (token: string) =>
    ({ params: { token }, body: { messages: [{ role: 'user', content: 'what did I write about the sea?' }] } } as any)

  it('runs no retrieval and no journals read: the context is what the client sent at call start', async () => {
    const token = await startCall()
    vi.mocked(PROMPTS.voiceChat).mockClear()
    const res = mockRes()
    await llmProxyHandler(turn(token), res)
    expect(res.writes.join('')).toContain('Hello there')
    expect(vi.mocked(PROMPTS.voiceChat).mock.calls[0][3]).toBe('CLIENT PASSAGES')
    expect(searchChunks).not.toHaveBeenCalled()
    expectNoFirestore()
  })

  it('uses an empty context when the client sent none', async () => {
    const token = await startCall({ ragContext: undefined })
    vi.mocked(PROMPTS.voiceChat).mockClear()
    await llmProxyHandler(turn(token), mockRes())
    expect(vi.mocked(PROMPTS.voiceChat).mock.calls[0][3]).toBe('')
  })

  it.each([
    ['flagged for a local model', () => commitItems(store, uid, [{ itemId: chatId, createdAtMs: 111, flags: { localModel: true } }])],
    ['deleted', () => commitItems(store, uid, [{ itemId: chatId, createdAtMs: 111, deleted: true }])],
    ['created again', () => commitItems(store, uid, [{ itemId: chatId, createdAtMs: 222 }])],
  ])('rechecks an issued session when the conversation is %s', async (_, change) => {
    const token = await startCall()
    await change()
    const res = mockRes()
    await llmProxyHandler(turn(token), res)
    expect(res.statusCode).toBe(403)
    expect(chatCompletion).not.toHaveBeenCalled()
    expect(getSession(token)).toBeUndefined()
    expectNoFirestore()
  })

  it('refuses the turn when the catalog becomes unreachable', async () => {
    const token = await startCall()
    _setVaultCatalogForTests(() => unreachableCatalog().store)
    const res = mockRes()
    await llmProxyHandler(turn(token), res)
    expect(res.statusCode).toBe(403)
    expect(chatCompletion).not.toHaveBeenCalled()
    expectNoFirestore()
  })
})

describe('vapi webhook, vault account', () => {
  it('reads the claimed owner from the call metadata', () => {
    expect(parseWebhookMessage({ message: { call: { metadata: { chatId, vaultUid: uid } } } }).vaultUid).toBe(uid)
    expect(parseWebhookMessage({ message: { call: { assistantOverrides: { metadata: { vaultUid: uid } } } } }).vaultUid).toBe(uid)
    expect(parseWebhookMessage({ message: { call: { metadata: { chatId } } } }).vaultUid).toBe('')
  })

  it('stages the recording and leaves a pointer in storage, with no Firestore read or write', async () => {
    ;(stageRecording as any).mockResolvedValue(`users/${uid}/voice-staging/call_1.wav`)
    const res = mockRes()
    await webhookHandler(endOfCall({ chatId, vaultUid: uid }), res)
    expect(stageRecording).toHaveBeenCalledWith(uid, 'call_1')
    expect(writeRecordingPointer).toHaveBeenCalledWith(uid, expect.objectContaining({
      chatId, callId: 'call_1', pendingRecordingKey: `users/${uid}/voice-staging/call_1.wav`, recordingDurationSeconds: 42,
    }))
    expect(res.body).toEqual({ ok: true })
    expectNoFirestore()
  })

  it.each([
    ['a conversation the owner does not have', { chatId: 'chat-of-someone-else', vaultUid: uid }, 'call_1'],
    ['a call ID that is not safe as an object name', { chatId, vaultUid: uid }, '../escape'],
  ])('stages nothing for %s', async (_, metadata, callId) => {
    const res = mockRes()
    await webhookHandler(endOfCall(metadata, callId), res)
    expect(stageRecording).not.toHaveBeenCalled()
    expect(writeRecordingPointer).not.toHaveBeenCalled()
    expect(res.body).toEqual({ ok: true })
    expectNoFirestore()
  })

  it('acks and stages nothing when the catalog is unreachable', async () => {
    _setVaultCatalogForTests(() => unreachableCatalog().store)
    const res = mockRes()
    await webhookHandler(endOfCall({ chatId, vaultUid: uid }), res)
    expect(stageRecording).not.toHaveBeenCalled()
    expect(res.body).toEqual({ ok: true })
    expectNoFirestore()
  })

  it('writes no pointer when the download fails', async () => {
    ;(stageRecording as any).mockResolvedValue(null)
    await webhookHandler(endOfCall({ chatId, vaultUid: uid }), mockRes())
    expect(writeRecordingPointer).not.toHaveBeenCalled()
  })

  it('does not trust an owner claim for a Firestore account: the chat document decides', async () => {
    const update = vi.fn()
    const chat = { exists: true, data: () => ({ userId: 'fs-owner' }) }
    const registry = { exists: true, data: () => ({ deleted: false }) }
    const ref = (path: string): any => ({
      path,
      get: async () => (path.startsWith('chats/') ? chat : registry),
      collection: (sub: string) => ({ doc: (id: string) => ref(`${path}/${sub}/${id}`) }),
    })
    const database: any = {
      collection: (name: string) => ({ doc: (id: string) => ref(`${name}/${id}`) }),
      runTransaction: async (fn: any) => fn({ get: (r: any) => r.get(), update: (r: any, d: any) => update(r.path, d), set: vi.fn() }),
    }
    ;(stageRecording as any).mockResolvedValue('users/fs-owner/voice-staging/call_1.wav')
    await webhookHandler(endOfCall({ chatId: 'chat-fs', vaultUid: 'someone-not-on-the-vault' }), mockRes(), database)
    expect(stageRecording).toHaveBeenCalledWith('fs-owner', 'call_1')
    expect(writeRecordingPointer).not.toHaveBeenCalled()
    expect(update.mock.calls[0][0]).toBe('chats/chat-fs')
  })

  it('a call begun before the switch: the old chat document names the owner and is not written', async () => {
    const database: any = {
      collection: (name: string) => ({ doc: (id: string) => ({
        path: `${name}/${id}`, get: async () => ({ exists: true, data: () => ({ userId: uid }) }),
      }) }),
      runTransaction: vi.fn(),
    }
    ;(stageRecording as any).mockResolvedValue(`users/${uid}/voice-staging/call_1.wav`)
    await webhookHandler(endOfCall({ chatId }), mockRes(), database)
    expect(writeRecordingPointer).toHaveBeenCalledWith(uid, expect.objectContaining({ chatId, callId: 'call_1' }))
    expect(database.runTransaction).not.toHaveBeenCalled()
  })
})

describe('vapi pending-recordings', () => {
  it('lists the pointers of a vault account', async () => {
    const pointer = { chatId, callId: 'call_1', pendingRecordingKey: `users/${uid}/voice-staging/call_1.wav`, recordingDurationSeconds: 42, stagedAtMs: 5 }
    ;(listRecordingPointers as any).mockResolvedValue([pointer])
    const res = mockRes()
    await pendingRecordingsHandler({ uid } as any, res)
    expect(res.body).toEqual({ recordings: [pointer] })
    expect(listRecordingPointers).toHaveBeenCalledWith(uid)
    expectNoFirestore()
  })

  it('answers an empty list for a Firestore account without any storage call', async () => {
    const res = mockRes()
    await pendingRecordingsHandler({ uid: 'firestore-user' } as any, res)
    expect(res.body).toEqual({ recordings: [] })
    expect(listRecordingPointers).not.toHaveBeenCalled()
  })

  it('answers 503 when the catalog is unreachable', async () => {
    _setVaultCatalogForTests(() => unreachableCatalog().store)
    const res = mockRes()
    await pendingRecordingsHandler({ uid } as any, res)
    expect(res.statusCode).toBe(503)
  })
})

describe('vapi recording-finalize, vault account', () => {
  const finalize = (body: Record<string, unknown>) => ({ uid, body } as any)

  it('deletes the staged audio and pointer, returns the path for the client to commit, writes no Firestore', async () => {
    const res = mockRes()
    await recordingFinalizeHandler(finalize({ chatId, callId: 'call_1', recordingPath: `users/${uid}/vault/objects/ab/0123` }), res)
    expect(res.body).toEqual({ ok: true, backend: 'vault', recordingPath: `users/${uid}/vault/objects/ab/0123` })
    expect(deleteRecordingPointer).toHaveBeenCalledWith(uid, 'call_1')
    expect(deleteStaging).not.toHaveBeenCalled()
    expectNoFirestore()
  })

  it('takes the call from a users/<uid>/voice/<callId>.wav path when no callId is sent', async () => {
    const res = mockRes()
    await recordingFinalizeHandler(finalize({ chatId, recordingPath: `users/${uid}/voice/call_9.wav` }), res)
    expect(res.statusCode).toBe(200)
    expect(deleteRecordingPointer).toHaveBeenCalledWith(uid, 'call_9')
  })

  it.each([
    ['a path outside the caller namespace', { chatId, callId: 'call_1', recordingPath: 'users/other/voice/call_1.wav' }, 403],
    ['a conversation the catalog does not know', { chatId: 'chat-unknown', callId: 'call_1', recordingPath: `users/${uid}/voice/call_1.wav` }, 403],
    ['no usable call ID', { chatId, recordingPath: `users/${uid}/vault/objects/ab/0123` }, 400],
    ['an unsafe call ID', { chatId, callId: '../x', recordingPath: `users/${uid}/voice/call_1.wav` }, 400],
  ])('refuses %s', async (_, body, status) => {
    const res = mockRes()
    await recordingFinalizeHandler(finalize(body), res)
    expect(res.statusCode).toBe(status)
    expect(deleteRecordingPointer).not.toHaveBeenCalled()
    expectNoFirestore()
  })

  it('answers 503 and writes to neither store when the catalog is unreachable', async () => {
    _setVaultCatalogForTests(() => unreachableCatalog().store)
    const res = mockRes()
    await recordingFinalizeHandler(finalize({ chatId, callId: 'call_1', recordingPath: `users/${uid}/voice/call_1.wav` }), res)
    expect(res.statusCode).toBe(503)
    expect(deleteRecordingPointer).not.toHaveBeenCalled()
    expectNoFirestore()
  })
})
