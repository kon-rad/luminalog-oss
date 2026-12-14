import { DeleteObjectCommand, GetObjectCommand, ListObjectsV2Command, PutObjectCommand } from '@aws-sdk/client-s3'
import { s3 } from './s3'
import { config } from '../config'

// Recording pointers for accounts whose journal lives in the vault.
//
// For a Firestore account the end-of-call webhook writes `pendingRecordingKey` on
// `chats/{id}` and the client finds it there. A vault account has no chat document
// the server may write, so the pointer is a small JSON object stored next to the
// staged recording, under the user's own prefix:
//
//   users/<uid>/voice-staging/<callId>.wav    staged plaintext audio (transient)
//   users/<uid>/voice-staging/<callId>.json   pointer: which conversation it belongs to
//
// The client lists its pointers through GET /v1/vapi/pending-recordings, encrypts
// and uploads the audio, commits the final key to its vault, then calls
// recording-finalize, which deletes both staging objects. Nothing here touches
// Firestore, and the pointer holds no title, text or transcript.

export interface RecordingPointer {
  chatId: string
  callId: string
  pendingRecordingKey: string
  recordingDurationSeconds: number | null
  stagedAtMs: number
}

/** Call IDs become part of an object key, so only a conservative alphabet is accepted. */
const CALL_ID_RE = /^[A-Za-z0-9_-]{1,128}$/
/** Upper bound on pointers read per request. Staging is transient, so the list is short. */
export const MAX_POINTERS = 50

export function isCallId(value: unknown): value is string {
  return typeof value === 'string' && CALL_ID_RE.test(value)
}

function assertUid(uid: string): void {
  if (!uid || uid.includes('/') || uid === '.' || uid === '..') throw new Error('Invalid account identifier')
}

function stagingPrefix(uid: string): string {
  assertUid(uid)
  return `users/${uid}/voice-staging/`
}

export function pointerKey(uid: string, callId: string): string {
  if (!isCallId(callId)) throw new Error('Invalid call identifier')
  return `${stagingPrefix(uid)}${callId}.json`
}

export function stagedAudioKey(uid: string, callId: string): string {
  if (!isCallId(callId)) throw new Error('Invalid call identifier')
  return `${stagingPrefix(uid)}${callId}.wav`
}

/** Record that a staged recording belongs to a conversation. Overwrites on webhook retry. */
export async function writeRecordingPointer(uid: string, pointer: RecordingPointer): Promise<void> {
  await s3.send(new PutObjectCommand({
    Bucket: config.AWS_S3_BUCKET,
    Key: pointerKey(uid, pointer.callId),
    Body: JSON.stringify({ v: 1, ...pointer }),
    ContentType: 'application/json',
  }))
}

/** The caller's pending recordings, oldest key first. A pointer that cannot be parsed is skipped. */
export async function listRecordingPointers(uid: string): Promise<RecordingPointer[]> {
  const prefix = stagingPrefix(uid)
  const page = await s3.send(new ListObjectsV2Command({ Bucket: config.AWS_S3_BUCKET, Prefix: prefix, MaxKeys: 1000 }))
  const keys = (page.Contents ?? [])
    .map(item => item.Key ?? '')
    .filter(key => key.startsWith(prefix) && key.endsWith('.json') && isCallId(key.slice(prefix.length, -5)))
    .slice(0, MAX_POINTERS)
  const pointers: RecordingPointer[] = []
  for (const key of keys) {
    try {
      const object = await s3.send(new GetObjectCommand({ Bucket: config.AWS_S3_BUCKET, Key: key }))
      const parsed = JSON.parse(await (object.Body as any).transformToString())
      const callId = key.slice(prefix.length, -5)
      if (typeof parsed?.chatId !== 'string' || !parsed.chatId) continue
      pointers.push({
        chatId: parsed.chatId,
        callId,
        // Derived from the object name, never trusted from the body.
        pendingRecordingKey: stagedAudioKey(uid, callId),
        recordingDurationSeconds: typeof parsed.recordingDurationSeconds === 'number' ? parsed.recordingDurationSeconds : null,
        stagedAtMs: typeof parsed.stagedAtMs === 'number' ? parsed.stagedAtMs : 0,
      })
    } catch {
      continue
    }
  }
  return pointers
}

/** Delete the staged audio and its pointer once the client holds the encrypted copy. Idempotent. */
export async function deleteRecordingPointer(uid: string, callId: string): Promise<void> {
  for (const Key of [stagedAudioKey(uid, callId), pointerKey(uid, callId)]) {
    await s3.send(new DeleteObjectCommand({ Bucket: config.AWS_S3_BUCKET, Key }))
  }
}
