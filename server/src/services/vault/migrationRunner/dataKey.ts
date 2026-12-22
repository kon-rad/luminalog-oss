// TEMPORARY (vault migration runner). Delete with the rest of this folder.
//
// The account data key as the run route receives it, and the check that it is
// the right key before a run may write anything.
//
// The API never held this key before: it stores only key slots wrapped under
// keys the clients hold, which it cannot open. So "the right key" is proven the
// way a client proves it, by opening ciphertext the account already has:
//
//   1. A vault header in storage (an earlier attempt wrote it): its `keyCheck`
//      must open with the key and name the vault.
//   2. Otherwise a small sample of the account's Firestore documents (the user
//      document, the first entries, then the first messages of the first
//      conversations): at least one existing field envelope must open under its
//      own context string.
//
//   3. An empty source must open the enrollment check bound to its current
//      recovery envelope and UID. Without proof the account stays closed.

import {
  HEADER_KEY,
  COPY_ORDER,
  isFieldEnvelope,
  openField,
  Unmappable,
  collectionFor,
  mapChat,
  mapJournal,
  mapMessage,
  mapUser,
  newMapStats,
  parseHeader,
  verifyKeyCheck,
  type FirestoreReader,
  type MapContext,
  type MigrationObjectStore,
} from './pkg.ts'

export const DATA_KEY_BYTES = 32
const BASE64_32_BYTES = /^[A-Za-z0-9+/]{43}=$/

/** Standard base64 of exactly 32 bytes, or null. The caller owns the buffer and zeroes it. */
export function decodeDataKey(value: unknown): Buffer | null {
  if (typeof value !== 'string' || !BASE64_32_BYTES.test(value)) return null
  const bytes = Buffer.from(value, 'base64')
  if (bytes.length !== DATA_KEY_BYTES) {
    bytes.fill(0)
    return null
  }
  return bytes
}

export type KeyVerdict = 'ok' | 'wrong' | 'unverifiable'

const SAMPLE_ENTRIES = 5
const SAMPLE_CHATS = 2
const SAMPLE_MESSAGES = 5

export async function verifyDataKey(input: {
  uid: string
  dek: CryptoKey
  reader: FirestoreReader
  store: Pick<MigrationObjectStore, 'get'>
  enrollmentCheck?: (uid: string) => Promise<unknown>
}): Promise<KeyVerdict> {
  const { uid, dek, reader, store } = input

  const header = await store.get(HEADER_KEY)
  if (header) {
    try {
      await verifyKeyCheck(dek, parseHeader(header.bytes))
      return 'ok'
    } catch {
      return 'wrong'
    }
  }

  const ctx: MapContext = { uid, dek, verifyDecrypt: true, stats: newMapStats() }
  let failures = 0
  const attempt = async (map: () => Promise<unknown>): Promise<void> => {
    try {
      await map()
    } catch (err) {
      // Any other refusal is about the document's shape, not about the key.
      if (err instanceof Unmappable && err.reason.startsWith('decrypt_failed')) failures++
      else if (!(err instanceof Error)) throw err
    }
  }

  const user = await reader.getDoc(`users/${uid}`)
  await attempt(() => mapUser(user, ctx))

  const entries = await reader.getPage({ ...collectionFor('journals', uid), limit: SAMPLE_ENTRIES })
  for (const doc of entries) await attempt(() => mapJournal(doc, ctx))

  if (ctx.stats.decryptionsChecked === 0) {
    const chats = await reader.getPage({ ...collectionFor('chats', uid), limit: SAMPLE_CHATS })
    for (const chat of chats) {
      let kind = 'chat'
      let sessionId: string | null = null
      await attempt(async () => {
        const mapped = await mapChat(chat, ctx)
        kind = mapped.record.kind
        sessionId = mapped.sessionId
      })
      const messages = await reader.getPage({ path: `chats/${chat.id}/messages`, limit: SAMPLE_MESSAGES })
      for (const message of messages) await attempt(() => mapMessage(message, { kind, sessionId }, ctx))
    }
  }

  if (ctx.stats.decryptionsChecked > 0) return 'ok'
  if (failures) return 'wrong'
  // Only a new, empty source can use enrollment proof. An old journal must
  // still prove its own ciphertext, even if a later device re-enrolled.
  if (!input.enrollmentCheck || !user) return 'unverifiable'
  const check = await input.enrollmentCheck(uid)
  if (!isFieldEnvelope(check)) return 'unverifiable'
  for (const key of COPY_ORDER) {
    if (key !== 'user' && await reader.count(collectionFor(key, uid)) !== 0) return 'unverifiable'
  }
  try {
    const mapped = await mapUser(user, ctx)
    const slot = mapped.keySlots.recovery
    if (!slot) return 'unverifiable'
    const aad = ['argo.enrollment.v1', uid, slot.iv, slot.ct, slot.tag].join(':')
    return await openField(dek, check, aad) === uid ? 'ok' : 'wrong'
  } catch { return 'wrong' }
}
