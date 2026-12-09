const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { before, after, test } = require('node:test')
const { initializeTestEnvironment, assertFails, assertSucceeds } = require('@firebase/rules-unit-testing')
const { doc, getDoc, setDoc, deleteDoc } = require('firebase/firestore')
let env
before(async () => { env = await initializeTestEnvironment({ projectId: 'demo-argo-persona-memory', firestore: { rules: readFileSync(join(__dirname, '../../firestore.rules'), 'utf8') } }) })
after(async () => { if (env) await env.cleanup() })
test('only the owner can access encrypted persona memories', async () => {
  const own = env.authenticatedContext('alice').firestore()
  const other = env.authenticatedContext('bob').firestore()
  const path = 'personaMemories/alice/personas/curie/memories/m1'
  const payload = { v: 1, alg: 'A256GCM', iv: 'synthetic', ct: 'synthetic', tag: 'synthetic' }
  await assertFails(setDoc(doc(own, path), { payload: 'plaintext' }))
  await assertFails(setDoc(doc(own, path), { payload, statement: 'plaintext' }))
  await assertSucceeds(setDoc(doc(own, path), { payload }))
  await assertSucceeds(getDoc(doc(own, path)))
  await assertFails(getDoc(doc(other, path)))
  await assertFails(setDoc(doc(other, path), { payload }))
  await assertFails(deleteDoc(doc(other, path)))
  await assertSucceeds(deleteDoc(doc(own, path)))
  const state = 'personaMemories/alice/personas/curie/state/extraction'
  await assertFails(setDoc(doc(own, state), { payload: 'plaintext' }))
  await assertSucceeds(setDoc(doc(own, state), { payload }))
  await assertFails(getDoc(doc(other, state)))
})
