import { afterAll, beforeAll, describe, expect, it } from 'vitest'
import { deleteApp, initializeApp, type App } from 'firebase-admin/app'
import { getAuth, type Auth } from 'firebase-admin/auth'
import { deleteFirebaseIdentity } from './authAdapter'

// Destructive fixtures run against the explicit local emulator only.
const local = process.env.FIREBASE_AUTH_EMULATOR_HOST === '127.0.0.1:19399'
describe.skipIf(!local)('Firebase identity cleanup', () => {
  let app: App, auth: Auth
  const uid = `synthetic-delete-${Date.now()}`, other = `${uid}-other`
  beforeAll(async () => {
    app = initializeApp({ projectId: 'demo-argo-persona-memory' }, `auth-${uid}`)
    auth = getAuth(app)
    await auth.createUser({ uid })
    await auth.createUser({ uid: other })
  })
  afterAll(async () => {
    for (const id of [uid, other]) await deleteFirebaseIdentity(auth, id)
    await deleteApp(app)
  })
  it('deletes only the synthetic account and safely retries', async () => {
    await deleteFirebaseIdentity(auth, uid)
    await expect(auth.getUser(uid)).rejects.toMatchObject({ code: 'auth/user-not-found' })
    expect((await auth.getUser(other)).uid).toBe(other)
    await expect(deleteFirebaseIdentity(auth, uid)).resolves.toBeUndefined()
  })
})
