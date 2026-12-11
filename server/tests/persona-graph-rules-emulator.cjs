// Synthetic persona lifecycle against the combined graph and persona rules.
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { test } = require('node:test')
const { initializeTestEnvironment, assertFails, assertSucceeds } = require('@firebase/rules-unit-testing')
const { doc, setDoc, updateDoc, deleteDoc, writeBatch } = require('firebase/firestore')

test('persona chat writes remain separate from the graph registry', async () => {
  const env = await initializeTestEnvironment({
    projectId: 'demo-argo-persona-graph',
    firestore: { rules: readFileSync(join(__dirname, '../../firestore.rules'), 'utf8') },
  })
  try {
    const own = env.authenticatedContext('fixture-owner').firestore()
    const foreign = env.authenticatedContext('fixture-other').firestore()
    const chat = doc(own, 'personaChats_dev/fixture-chat')
    const message = doc(own, 'personaChats_dev/fixture-chat/messages/fixture-message')
    await assertSucceeds(setDoc(chat, { userId: 'fixture-owner', kind: 'voice', personaId: 'mentor' }))
    const batch = writeBatch(own)
    batch.set(message, { text: 'synthetic-ciphertext', role: 'user' })
    batch.update(chat, { lastMessageAt: new Date() })
    await assertSucceeds(batch.commit())
    await assertSucceeds(updateDoc(chat, { title: 'synthetic-ciphertext', recordingPath: 'fixture' }))
    await assertFails(updateDoc(doc(foreign, chat.path), { title: 'other' }))
    await assertSucceeds(deleteDoc(message))
    await assertSucceeds(deleteDoc(chat))
  } finally { await env.cleanup() }
})
