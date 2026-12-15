// Vault write fence rules. Run with `npm run test:vault-fence-rules`
// (Firestore emulator, demo project ID, synthetic data only).
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { before, after, test } = require('node:test')
const { initializeTestEnvironment, assertFails, assertSucceeds } = require('@firebase/rules-unit-testing')
const {
  collection, deleteDoc, deleteField, doc, getDoc, getDocs, query, setDoc, updateDoc, where, writeBatch,
} = require('firebase/firestore')

let env
const other = 'fence-other'
const incarnation = '11111111-1111-4111-8111-111111111111'
const envelope = { v: 1, alg: 'A256GCM', iv: 'A'.repeat(16), ct: 'YWJj', tag: 'A'.repeat(22) + '==' }

// Accounts that must behave exactly as before the fence existed.
const openAccounts = {
  'fence-no-profile': null,
  'fence-no-field': { displayName: 'synthetic' },
  'fence-firestore': { displayName: 'synthetic', journalStore: 'firestore' },
}
// Accounts switched to the vault. The map is the shape the migration route
// writes while a switch is pending; anything but absent or 'firestore' fences.
const fencedAccounts = {
  'fence-vault': { displayName: 'synthetic', journalStore: 'vault' },
  'fence-pending': { displayName: 'synthetic', journalStore: { backend: 'vault', pending: true } },
}

// Every fenced document path, with a valid create payload and a valid update.
function fencedPaths(uid) {
  return [
    { name: 'journals', path: `journals/${uid}-j1`, data: { userId: uid, content: 'v1' }, patch: { content: 'v2' } },
    { name: 'chats', path: `chats/${uid}-c1`, data: { userId: uid, kind: 'text' }, patch: { kind: 'voice' } },
    { name: 'chats/messages', path: `chats/${uid}-parent/messages/m1`, data: { role: 'user' }, patch: { role: 'assistant' } },
    { name: 'dailyReports', path: `dailyReports/${uid}/days/2026-01-01`, data: { date: '2026-01-01' }, patch: { totalWords: 2 } },
    { name: 'dailyEncouragements/messages', path: `dailyEncouragements/${uid}/messages/m1`, data: { text: envelope }, patch: { seen: true } },
    { name: 'dailyEncouragements/inputs', path: `dailyEncouragements/${uid}/inputs/2026-01-01`, data: { user: envelope }, patch: { seen: true } },
    { name: 'userFacts/facts', path: `userFacts/${uid}/facts/f1`, data: { status: 'active' }, patch: { status: 'retired' } },
    { name: 'userFacts/state', path: `userFacts/${uid}/state/extraction`, data: { processed: 1 }, patch: { processed: 2 } },
    {
      name: 'userFacts/graphSourceRegistry',
      path: `userFacts/${uid}/graphSourceRegistry/journal_${uid}-j1`,
      data: { incarnation, generation: 1, deleted: false },
      patch: { generation: 2 },
      neverDeletable: true,
    },
  ]
}

async function admin(work) {
  await env.withSecurityRulesDisabled((ctx) => work(ctx.firestore()))
}

before(async () => {
  env = await initializeTestEnvironment({
    projectId: 'demo-argo-vault-fence',
    firestore: { rules: readFileSync(join(__dirname, '../../firestore.rules'), 'utf8') },
  })
  await env.clearFirestore()
  await admin(async (db) => {
    for (const [uid, profile] of Object.entries({ ...openAccounts, ...fencedAccounts })) {
      if (profile) await setDoc(doc(db, `users/${uid}`), profile)
      // The parent chat that the messages rule resolves ownership through.
      await setDoc(doc(db, `chats/${uid}-parent`), { userId: uid, kind: 'text' })
    }
  })
})
after(async () => { if (env) await env.cleanup() })

for (const uid of Object.keys(openAccounts)) {
  test(`${uid}: every fenced path keeps today's owner access`, async () => {
    const own = env.authenticatedContext(uid).firestore()
    const foreign = env.authenticatedContext(other).firestore()
    for (const item of fencedPaths(uid)) {
      const ref = doc(own, item.path)
      await assertSucceeds(setDoc(ref, item.data), `${item.name} create`)
      await assertSucceeds(getDoc(ref), `${item.name} read`)
      await assertSucceeds(updateDoc(ref, item.patch), `${item.name} update`)
      await assertFails(getDoc(doc(foreign, item.path)))
      await assertFails(updateDoc(doc(foreign, item.path), item.patch))
      await assertFails(deleteDoc(doc(foreign, item.path)))
      if (item.neverDeletable) await assertFails(deleteDoc(ref))
      else await assertSucceeds(deleteDoc(ref), `${item.name} delete`)
    }
    await assertSucceeds(getDocs(query(collection(own, 'journals'), where('userId', '==', uid))))
    const batch = writeBatch(own)
    batch.set(doc(own, `journals/${uid}-batch`), { userId: uid, content: 'v1' })
    batch.set(doc(own, `userFacts/${uid}/graphSourceRegistry/journal_${uid}-batch`), { incarnation, generation: 1, deleted: false })
    await assertSucceeds(batch.commit())
  })
}

for (const uid of Object.keys(fencedAccounts)) {
  test(`${uid}: owner reads every fenced path but cannot create, update or delete`, async () => {
    const own = env.authenticatedContext(uid).firestore()
    const foreign = env.authenticatedContext(other).firestore()
    for (const item of fencedPaths(uid)) {
      const ref = doc(own, item.path)
      await assertFails(setDoc(ref, item.data), `${item.name} create`)
      await admin((db) => setDoc(doc(db, item.path), item.data))
      await assertSucceeds(getDoc(ref), `${item.name} read`)
      await assertFails(updateDoc(ref, item.patch), `${item.name} update`)
      await assertFails(setDoc(ref, item.data), `${item.name} overwrite`)
      await assertFails(deleteDoc(ref), `${item.name} delete`)
      await assertFails(getDoc(doc(foreign, item.path)))
      await assertFails(setDoc(doc(foreign, item.path), item.data))
      await assertFails(deleteDoc(doc(foreign, item.path)))
    }
    await assertSucceeds(getDocs(query(collection(own, 'journals'), where('userId', '==', uid))))
    await assertSucceeds(getDocs(query(collection(own, 'chats'), where('userId', '==', uid))))
    await assertSucceeds(getDocs(collection(own, `chats/${uid}-parent/messages`)))
    await assertSucceeds(getDocs(collection(own, `dailyReports/${uid}/days`)))
    await assertSucceeds(getDocs(collection(own, `userFacts/${uid}/facts`)))
    const batch = writeBatch(own)
    batch.set(doc(own, `journals/${uid}-batch`), { userId: uid, content: 'v1' })
    batch.set(doc(own, `userFacts/${uid}/graphSourceRegistry/journal_${uid}-batch`), { incarnation, generation: 1, deleted: false })
    await assertFails(batch.commit())
  })

  test(`${uid}: data that stays on Firebase is still writable`, async () => {
    const own = env.authenticatedContext(uid).firestore()
    await assertSucceeds(getDoc(doc(own, `users/${uid}`)))
    await assertSucceeds(updateDoc(doc(own, `users/${uid}`), { 'stats.totalWords': 10, voiceCredits: 3 }))
    await assertSucceeds(setDoc(doc(own, `users/${uid}/quizAttempts/a1`), { score: 1 }))
    await assertSucceeds(setDoc(doc(own, `users/${uid}/infoArchive/r1`), { payload: envelope }))
    await assertSucceeds(setDoc(doc(own, `userFacts/${uid}/graphCandidates/${'b'.repeat(64)}`), { sourceKey: 'a'.repeat(64), payload: envelope }))
    await assertSucceeds(setDoc(doc(own, `personaMemories/${uid}/personas/curie/memories/m1`), { payload: envelope }))
    await assertSucceeds(setDoc(doc(own, `personaChats_dev/${uid}-p1`), { userId: uid, kind: 'voice' }))
    await assertSucceeds(setDoc(doc(own, `personaChats_dev/${uid}-p1/messages/m1`), { role: 'user' }))
    // The rest of the collections the migration leaves on Firebase: graph
    // suggestions, owner records and decisions, and persona memory state.
    const uuid = (n) => `${String(n).repeat(8)}-1111-4111-8111-111111111111`
    const owned = { payload: envelope, etag: uuid(2), prior: '' }
    await assertSucceeds(setDoc(doc(own, `userFacts/${uid}/graphCandidateTombstones/${'c'.repeat(64)}`), { payload: envelope }))
    for (const kind of ['graphOwnerIdentities', 'graphOwnerRelationships', 'graphOwnerNotes']) {
      const ref = doc(own, `userFacts/${uid}/${kind}/${uuid(3)}`)
      await assertSucceeds(setDoc(ref, owned), `${kind} create`)
      await assertSucceeds(setDoc(ref, { payload: envelope, etag: uuid(4), prior: uuid(2) }), `${kind} update`)
      await assertSucceeds(getDoc(ref), `${kind} read`)
    }
    await assertSucceeds(setDoc(doc(own, `userFacts/${uid}/graphOwnerMentionDecisions/${'d'.repeat(64)}`), owned))
    await assertSucceeds(setDoc(doc(own, `userFacts/${uid}/graphOwnerRelationDecisions/${'e'.repeat(64)}`), { payload: envelope }))
    await assertSucceeds(deleteDoc(doc(own, `userFacts/${uid}/graphCandidates/${'b'.repeat(64)}`)))
    await assertSucceeds(setDoc(doc(own, `personaMemories/${uid}/personas/curie/state/s1`), { payload: envelope }))
    await assertSucceeds(updateDoc(doc(own, `personaChats_dev/${uid}-p1`), { kind: 'text' }))
    await assertSucceeds(updateDoc(doc(own, `users/${uid}/infoArchive/r1`), { payload: envelope }))
    // Another account still cannot touch any of it.
    const foreign = env.authenticatedContext(other).firestore()
    await assertFails(getDoc(doc(foreign, `userFacts/${uid}/graphOwnerNotes/${uuid(3)}`)))
    await assertFails(setDoc(doc(foreign, `users/${uid}/infoArchive/r2`), { payload: envelope }))
    await assertFails(getDoc(doc(foreign, `personaChats_dev/${uid}-p1`)))
  })

  test(`${uid}: the client cannot change, clear or drop journalStore`, async () => {
    const own = env.authenticatedContext(uid).firestore()
    const profile = doc(own, `users/${uid}`)
    await assertFails(updateDoc(profile, { journalStore: 'firestore' }))
    await assertFails(updateDoc(profile, { journalStore: deleteField() }))
    await assertFails(updateDoc(profile, { journalStore: null }))
    await assertFails(updateDoc(profile, { 'journalStore.backend': 'firestore' }))
    await assertFails(setDoc(profile, { displayName: 'synthetic' }))
    await assertFails(setDoc(profile, { displayName: 'synthetic', journalStore: 'firestore' }))
    await assertFails(deleteDoc(profile))
    // Still fenced after every attempt.
    await assertFails(setDoc(doc(own, `journals/${uid}-after`), { userId: uid, content: 'v1' }))
  })
}

test('an unfenced client cannot set journalStore on create or update', async () => {
  const fresh = env.authenticatedContext('fence-fresh').firestore()
  const profile = doc(fresh, 'users/fence-fresh')
  await assertFails(setDoc(profile, { displayName: 'synthetic', journalStore: 'vault' }))
  await assertFails(setDoc(profile, { displayName: 'synthetic', journalStore: 'firestore' }))
  await assertSucceeds(setDoc(profile, { displayName: 'synthetic' }))
  await assertFails(updateDoc(profile, { journalStore: 'vault' }))
  await assertFails(updateDoc(profile, { journalStore: 'firestore' }))
  await assertFails(setDoc(profile, { displayName: 'synthetic', journalStore: 'vault' }, { merge: true }))
  await assertSucceeds(updateDoc(profile, { displayName: 'changed' }))
  // Unfenced profile delete works as before.
  await assertSucceeds(deleteDoc(profile))

  const marked = env.authenticatedContext('fence-firestore').firestore()
  await assertFails(updateDoc(doc(marked, 'users/fence-firestore'), { journalStore: 'vault' }))
  await assertFails(updateDoc(doc(marked, 'users/fence-firestore'), { journalStore: deleteField() }))
  await assertSucceeds(updateDoc(doc(marked, 'users/fence-firestore'), { displayName: 'changed' }))
})

test('another user cannot touch a profile or its journalStore', async () => {
  const foreign = env.authenticatedContext(other).firestore()
  const anonymous = env.unauthenticatedContext().firestore()
  for (const uid of ['fence-vault', 'fence-no-field']) {
    await assertFails(getDoc(doc(foreign, `users/${uid}`)))
    await assertFails(updateDoc(doc(foreign, `users/${uid}`), { journalStore: 'firestore' }))
    await assertFails(updateDoc(doc(foreign, `users/${uid}`), { displayName: 'x' }))
    await assertFails(deleteDoc(doc(foreign, `users/${uid}`)))
    await assertFails(getDoc(doc(anonymous, `users/${uid}`)))
  }
  await assertFails(setDoc(doc(anonymous, 'journals/anon'), { userId: 'fence-no-field', content: 'v1' }))
  // Claiming a fenced owner's uid in the payload does not help.
  await assertFails(setDoc(doc(foreign, 'journals/forged'), { userId: 'fence-vault', content: 'v1' }))
})
