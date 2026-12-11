import { afterAll, beforeAll, describe, expect, it } from 'vitest'
import { initializeApp, deleteApp, type App } from 'firebase-admin/app'
import { getFirestore, type Firestore } from 'firebase-admin/firestore'
import { deleteOwnedFirestoreData, verifyOwnedFirestoreDataAbsent } from './firestoreData'

const local = process.env.FIRESTORE_EMULATOR_HOST === '127.0.0.1:19380'
describe.skipIf(!local)('Firestore account data cleanup', () => {
  let app: App, db: Firestore
  const uid = `synthetic-${Date.now()}`, other = `${uid}-other`
  beforeAll(() => {
    app = initializeApp({ projectId: 'demo-argo-persona-memory' }, `data-${uid}`)
    db = getFirestore(app)
  })
  afterAll(async () => {
    await deleteOwnedFirestoreData(db, uid, '_fixture')
    await deleteOwnedFirestoreData(db, other, '_fixture')
    await deleteApp(app)
  })
  it('removes owned records and missing-parent subtrees, preserving another account', async () => {
    const writeFixture = async (owner: string) => {
      await db.collection('users').doc(owner).set({ example: true })
      await db.collection('accountUploadLeases').doc(owner).set({ lastIssuedAt: 1 })
      await db.collection('users').doc(owner).collection('keys').doc('a').set({ example: true })
      // The parent does not exist, as with encrypted persona memory paths.
      await db.collection('personaMemories').doc(owner).collection('personas').doc('curie').collection('memories').doc('a').set({ encrypted: true })
      await db.collection('userFacts').doc(owner).collection('facts').doc('a').set({ encrypted: true })
      await db.collection('dailyReports').doc(owner).collection('days').doc('a').set({ encrypted: true })
      await db.collection('dailyEncouragements').doc(owner).collection('messages').doc('a').set({ encrypted: true })
      for (const [collection, field] of [['journals', 'userId'], ['chats', 'userId'], ['personaChats_fixture', 'userId'], ['vectors', 'userId'], ['personaFavorites_fixture', 'uid'], ['personaConversationStats_fixture', 'uid'], ['usernames', 'uid'], ['walletLinksSolana', 'uid'], ['infoRequests', 'recipientUid']] as const) {
        await db.collection(collection).doc(owner).set({ [field]: owner })
      }
      await db.collection('chats').doc(owner).collection('messages').doc('a').set({ encrypted: true })
    }
    await writeFixture(uid)
    await writeFixture(other)
    const orphan = `${uid}-orphan`
    await db.collection('userFacts').doc(uid).collection('graphSourceRegistry').doc(`chat_${orphan}`).set({ deleted: true })
    await db.collection('chats').doc(orphan).collection('messages').doc('a').set({ encrypted: true })
    // A conflicting registry must never delete a live chat belonging to someone else.
    await db.collection('userFacts').doc(uid).collection('graphSourceRegistry').doc(`chat_${other}`).set({ deleted: true })
    expect(await verifyOwnedFirestoreDataAbsent(db, uid, '_fixture')).toBe(false)
    await deleteOwnedFirestoreData(db, uid, '_fixture')
    expect(await verifyOwnedFirestoreDataAbsent(db, uid, '_fixture')).toBe(true)
    expect((await db.collection('accountUploadLeases').doc(uid).get()).exists).toBe(false)
    expect((await db.collection('personaMemories').doc(uid).collection('personas').doc('curie').collection('memories').doc('a').get()).exists).toBe(false)
    expect((await db.collection('chats').doc(uid).collection('messages').doc('a').get()).exists).toBe(false)
    expect((await db.collection('chats').doc(orphan).collection('messages').doc('a').get()).exists).toBe(false)
    expect(await verifyOwnedFirestoreDataAbsent(db, other, '_fixture')).toBe(false)
    expect((await db.collection('chats').doc(other).collection('messages').doc('a').get()).exists).toBe(true)
    // Retrying after completion is safe.
    await deleteOwnedFirestoreData(db, uid, '_fixture')
    expect(await verifyOwnedFirestoreDataAbsent(db, uid, '_fixture')).toBe(true)
  }, 30000)
})
