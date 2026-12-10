import { afterAll, beforeAll, describe, expect, it } from 'vitest'
import { initializeApp, deleteApp, type App } from 'firebase-admin/app'
import { getFirestore, type Firestore } from 'firebase-admin/firestore'
import { FirestoreDeletionJobStore } from './firestoreJobStore'

// Explicitly require a local emulator. Never run destructive fixture cleanup on a live project.
const local = process.env.FIRESTORE_EMULATOR_HOST === '127.0.0.1:19380'
describe.skipIf(!local)('Firestore deletion job transactions', () => {
  let app: App, db: Firestore, store: FirestoreDeletionJobStore
  const uid = `synthetic-a-${Date.now()}`, other = `${uid}-other`
  beforeAll(() => {
    app = initializeApp({ projectId: 'demo-argo-persona-memory' }, `deletion-${uid}`)
    db = getFirestore(app)
    store = new FirestoreDeletionJobStore(db)
  })
  afterAll(async () => {
    for (const id of [uid, other]) {
      await db.collection('accountDeletionMarkers').doc(id).delete()
      await db.collection('accountDeletionJobs').doc(id).delete()
    }
    await db.collection('accountDeletionReceipts').doc('a'.repeat(64)).delete()
    await db.collection('accountDeletionReceipts').doc('b'.repeat(64)).delete()
    await deleteApp(app)
  })
  it('atomically creates one marker and one job under concurrent requests', async () => {
    const [one, two] = await Promise.all([store.start(uid, 1, 'a'.repeat(64)), store.start(uid, 1, 'b'.repeat(64))])
    expect(one.uid).toBe(two.uid)
    expect(one.state).toBe(two.state)
    expect((await db.collection('accountDeletionMarkers').doc(uid).get()).data()?.status).toBe('deleting')
    expect((await db.collection('accountDeletionJobs').doc(uid).get()).data()?.uid).toBe(uid)
    expect((await db.collection('accountDeletionJobs').doc(other).get()).exists).toBe(false)
  })
  it('only allows one unexpired claim and resumes after a worker crash', async () => {
    const [one, two] = await Promise.all([store.claim(uid, 'one', 100, 100), store.claim(uid, 'two', 100, 100)])
    expect([one, two].filter(Boolean)).toHaveLength(1)
    const newWorker = new FirestoreDeletionJobStore(db)
    expect(await newWorker.claim(uid, 'resumed', 199, 100)).toBeNull()
    expect(await newWorker.claim(uid, 'resumed', 200, 100)).not.toBeNull()
    expect(await store.updateClaimed(uid, one ? 'one' : 'two', { state: 'completed' })).toBe(false)
  })
})
