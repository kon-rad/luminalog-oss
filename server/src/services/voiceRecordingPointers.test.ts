import { beforeEach, describe, expect, it, vi } from 'vitest'

const { sendMock } = vi.hoisted(() => ({ sendMock: vi.fn() }))
vi.mock('../config', () => ({ config: { AWS_S3_BUCKET: 'test-bucket' } }))
vi.mock('./s3', () => ({ s3: { send: sendMock } }))
vi.mock('@aws-sdk/client-s3', () => {
  const command = (kind: string) => class { kind = kind; constructor(public input: any) {} }
  return {
    PutObjectCommand: command('put'),
    GetObjectCommand: command('get'),
    DeleteObjectCommand: command('delete'),
    ListObjectsV2Command: command('list'),
  }
})

import {
  deleteRecordingPointer,
  isCallId,
  listRecordingPointers,
  pointerKey,
  stagedAudioKey,
  writeRecordingPointer,
} from './voiceRecordingPointers'

beforeEach(() => { sendMock.mockReset() })

describe('recording pointer keys', () => {
  it('keeps the pointer beside the staged audio under the user prefix', () => {
    expect(pointerKey('u1', 'call_9')).toBe('users/u1/voice-staging/call_9.json')
    expect(stagedAudioKey('u1', 'call_9')).toBe('users/u1/voice-staging/call_9.wav')
  })

  it('accepts only call IDs that are safe as an object name', () => {
    expect(isCallId('019a-bc_D')).toBe(true)
    for (const bad of ['', '../x', 'a/b', 'a.b', 'a b', undefined, 7]) expect(isCallId(bad)).toBe(false)
    expect(() => pointerKey('u1', '../x')).toThrow('Invalid call identifier')
    expect(() => pointerKey('a/b', 'call_1')).toThrow('Invalid account identifier')
  })
})

describe('recording pointer storage', () => {
  it('writes the pointer as JSON with no content fields', async () => {
    sendMock.mockResolvedValue({})
    await writeRecordingPointer('u1', {
      chatId: 'chat-1', callId: 'call_1', pendingRecordingKey: 'users/u1/voice-staging/call_1.wav',
      recordingDurationSeconds: 42, stagedAtMs: 5,
    })
    const put = sendMock.mock.calls[0][0]
    expect(put.kind).toBe('put')
    expect(put.input.Bucket).toBe('test-bucket')
    expect(put.input.Key).toBe('users/u1/voice-staging/call_1.json')
    expect(JSON.parse(put.input.Body)).toEqual({
      v: 1, chatId: 'chat-1', callId: 'call_1', pendingRecordingKey: 'users/u1/voice-staging/call_1.wav',
      recordingDurationSeconds: 42, stagedAtMs: 5,
    })
  })

  it('lists only the caller prefix and derives the audio key from the object name', async () => {
    sendMock.mockImplementation(async (cmd: any) => {
      if (cmd.kind === 'list') return { Contents: [
        { Key: 'users/u1/voice-staging/call_1.wav' },
        { Key: 'users/u1/voice-staging/call_1.json' },
        { Key: 'users/u1/voice-staging/call_2.json' },
        { Key: 'users/u1/voice-staging/bad name.json' },
      ] }
      if (cmd.input.Key.endsWith('call_1.json')) {
        return { Body: { transformToString: async () => JSON.stringify({
          chatId: 'chat-1', recordingDurationSeconds: 42, stagedAtMs: 5,
          pendingRecordingKey: 'users/someone-else/voice-staging/x.wav',
        }) } }
      }
      return { Body: { transformToString: async () => 'not json' } }
    })
    expect(await listRecordingPointers('u1')).toEqual([{
      chatId: 'chat-1', callId: 'call_1', pendingRecordingKey: 'users/u1/voice-staging/call_1.wav',
      recordingDurationSeconds: 42, stagedAtMs: 5,
    }])
    expect(sendMock.mock.calls[0][0].input.Prefix).toBe('users/u1/voice-staging/')
    expect(sendMock.mock.calls.filter(c => c[0].kind === 'get')).toHaveLength(2)
  })

  it('deletes the staged audio and the pointer', async () => {
    sendMock.mockResolvedValue({})
    await deleteRecordingPointer('u1', 'call_1')
    expect(sendMock.mock.calls.map(c => [c[0].kind, c[0].input.Key])).toEqual([
      ['delete', 'users/u1/voice-staging/call_1.wav'],
      ['delete', 'users/u1/voice-staging/call_1.json'],
    ])
  })
})
