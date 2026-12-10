import { beforeEach, describe, expect, it, vi } from 'vitest'

const { docs, collection, runTransaction } = vi.hoisted(() => {
  const docs = new Map<string, any>()
  const collection = (name: string) => ({ doc: (id: string) => ({ key: `${name}/${id}` }) })
  const runTransaction = async (fn: (tx: any) => Promise<unknown>) => fn({
    get: async (ref: any) => ({ exists: docs.has(ref.key), data: () => docs.get(ref.key) }),
    update: (ref: any, patch: any) => docs.set(ref.key, { ...docs.get(ref.key), ...patch }),
    set: (ref: any, data: any) => docs.set(ref.key, { ...docs.get(ref.key), ...data }),
  })
  return { docs, collection, runTransaction }
})
vi.mock('../middleware/firebaseAuth', () => ({ db: { collection, runTransaction }, firebaseAuth: vi.fn() }))
import { recordPersonaConversationHandler } from './personas'

async function send(uid: string, chatId: string, rating?: unknown) {
  const res: any = { code: 200, status(code: number) { this.code = code; return this }, json(body: any) { this.body = body; return this } }
  await recordPersonaConversationHandler({ uid, params: { id: 'mentor', chatId }, body: { rating } } as any, res)
  return res
}

beforeEach(() => {
  docs.clear()
  docs.set('personas_dev/mentor', { id: 'mentor', visible: true, reviewRequired: false })
  docs.set('personaChats_dev/call-1', { userId: 'user-1', personaId: 'mentor', kind: 'voice' })
})

describe('persona activity aggregation', () => {
  it('does not save a late conversation receipt for a deleted account', async () => {
    docs.set('accountDeletionMarkers/user-1', { status: 'deleting' })
    expect((await send('user-1', 'call-1')).code).toBe(403)
    expect(docs.has('personaConversationStats_dev/call-1')).toBe(false)
  })
  it('counts each conversation and rating once, including retries', async () => {
    expect((await send('user-1', 'call-1')).code).toBe(200)
    await send('user-1', 'call-1')
    await send('user-1', 'call-1', 5)
    await send('user-1', 'call-1', 5)
    expect(docs.get('personas_dev/mentor')).toMatchObject({ chatCount: 1, ratingCount: 1, ratingSum: 5 })
    expect((await send('user-1', 'call-1', 3)).code).toBe(409)
  })
  it('rejects another user, invalid rating and rating a text chat', async () => {
    expect((await send('user-2', 'call-1')).code).toBe(403)
    expect((await send('user-1', 'call-1', 6)).code).toBe(400)
    docs.set('personaChats_dev/text-1', { userId: 'user-1', personaId: 'mentor', kind: 'text' })
    expect((await send('user-1', 'text-1', 4)).code).toBe(403)
    expect(docs.get('personas_dev/mentor').chatCount).toBeUndefined()
  })
})
