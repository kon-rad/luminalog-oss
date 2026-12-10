import { afterAll, beforeAll, describe, expect, it } from 'vitest'
import { deleteApp, initializeApp, type App } from 'firebase-admin/app'
import { getFirestore, type Firestore } from 'firebase-admin/firestore'
import { deleteOwnedCardGameAnswers } from './cardGameData'

const local = process.env.FIRESTORE_EMULATOR_HOST === '127.0.0.1:19380'
describe.skipIf(!local)('public card-game deletion', () => {
  let app: App, db: Firestore
  const uid = `fixture-${Date.now()}`, other = `${uid}-other`, room = 'ZZ9999'
  beforeAll(() => { app = initializeApp({ projectId: 'demo-argo-persona-memory' }, `card-${uid}`); db = getFirestore(app) })
  afterAll(async () => { await db.recursiveDelete(db.collection('cardGameRooms').doc(room)); await deleteApp(app) })
  it('deletes only the owner answer and exact media, preserving shared room', async () => {
    const roomRef = db.collection('cardGameRooms').doc(room)
    await roomRef.set({ answerCount: 2 })
    await roomRef.collection('answers').doc('first').set({ uid, s3Key: `public/cardgame/${room}/first.webm` })
    await roomRef.collection('answers').doc('second').set({ uid: other, s3Key: `public/cardgame/${room}/second.webm` })
    const removed: string[] = []
    await deleteOwnedCardGameAnswers(db, uid, async key => { removed.push(key) })
    expect(removed).toEqual([`public/cardgame/${room}/first.webm`])
    expect((await roomRef.collection('answers').doc('first').get()).exists).toBe(false)
    expect((await roomRef.collection('answers').doc('second').get()).exists).toBe(true)
    expect((await roomRef.get()).get('answerCount')).toBe(1)
    await deleteOwnedCardGameAnswers(db, uid, async () => { throw new Error('Unexpected retry') })
    expect((await roomRef.get()).get('answerCount')).toBe(1)
  }, 30000)
  it('does not delete a media key shared by another answer', async () => {
    const roomRef = db.collection('cardGameRooms').doc(room)
    await roomRef.collection('answers').doc('shared').set({ uid, s3Key: `public/cardgame/${room}/shared.webm` })
    await roomRef.collection('answers').doc('other-shared').set({ uid: other, s3Key: `public/cardgame/${room}/shared.webm` })
    let called = false
    await expect(deleteOwnedCardGameAnswers(db, uid, async () => { called = true })).rejects.toThrow('media key is shared')
    expect(called).toBe(false)
    expect((await roomRef.collection('answers').doc('shared').get()).exists).toBe(true)
    await roomRef.collection('answers').doc('shared').delete()
    await roomRef.collection('answers').doc('other-shared').delete()
  })
  it('preserves the answer if media deletion fails', async () => {
    const roomRef = db.collection('cardGameRooms').doc(room)
    await roomRef.collection('answers').doc('fail').set({ uid, s3Key: `public/cardgame/${room}/fail.webm` })
    await expect(deleteOwnedCardGameAnswers(db, uid, async () => { throw new Error('storage unavailable') })).rejects.toThrow('storage unavailable')
    expect((await roomRef.collection('answers').doc('fail').get()).exists).toBe(true)
  })
})
