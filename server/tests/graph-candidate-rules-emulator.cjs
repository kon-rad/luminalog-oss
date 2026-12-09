// Run with the Firestore emulator and @firebase/rules-unit-testing available.
// Uses only demo project IDs and synthetic ciphertext envelopes.
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const assert = require('node:assert/strict')
const { before, after, test } = require('node:test')
const { initializeTestEnvironment, assertFails, assertSucceeds } = require('@firebase/rules-unit-testing')
const { doc, getDoc, setDoc, updateDoc, deleteDoc, runTransaction, writeBatch } = require('firebase/firestore')

let env
const owner = 'synthetic-owner'
const other = 'synthetic-other'
const sourceKey = 'a'.repeat(64)
const candidateID = 'b'.repeat(64)
const candidatePath = `userFacts/${owner}/graphCandidates/${candidateID}`
const tombstonePath = `userFacts/${owner}/graphCandidateTombstones/${sourceKey}`
const envelope = { v: 1, alg: 'A256GCM', iv: 'A'.repeat(16), ct: 'YWJj', tag: 'A'.repeat(22) + '==' }

before(async () => {
  env = await initializeTestEnvironment({
    projectId: 'demo-argo-graph-candidates',
    firestore: { rules: readFileSync(join(__dirname, '../../firestore.rules'), 'utf8') },
  })
})
after(async () => { if (env) await env.cleanup() })

test('legacy unversioned journal and chat writes are rejected', async () => {
  const own = env.authenticatedContext(owner).firestore()
  const journal = doc(own, 'journals/legacy-generation-gap')
  const chat = doc(own, 'chats/legacy-chat-gap')
  const incarnation = '11111111-1111-4111-8111-111111111111'

  // Missing generation/incarnation/registry
  await assertFails(setDoc(journal, { userId: owner, content: 'synthetic' }))
  await assertFails(setDoc(chat, { userId: owner, title: 'synthetic' }))

  // Versioned fields without atomic registry doc
  await assertFails(setDoc(journal, {
    userId: owner, content: 'synthetic',
    graphSourceIncarnation: incarnation, graphSourceGeneration: 1,
  }))
  await assertFails(setDoc(chat, {
    userId: owner, title: 'synthetic',
    graphSourceIncarnation: incarnation, graphSourceGeneration: 1,
  }))
})

test('valid atomic journal create, update, and delete with registry pass and prevent recreation', async () => {
  const own = env.authenticatedContext(owner).firestore()
  const foreign = env.authenticatedContext(other).firestore()
  const journalId = 'atomic-journal-1'
  const journal = doc(own, `journals/${journalId}`)
  const registry = doc(own, `userFacts/${owner}/graphSourceRegistry/journal_${journalId}`)
  const incarnation = '11111111-1111-4111-8111-111111111111'

  // Create atomically
  let batch = writeBatch(own)
  batch.set(registry, { incarnation, generation: 1, deleted: false })
  batch.set(journal, {
    userId: owner, content: 'v1',
    graphSourceIncarnation: incarnation, graphSourceGeneration: 1,
  })
  await assertSucceeds(batch.commit())

  // Foreign cannot read or mutate registry
  await assertFails(getDoc(doc(foreign, registry.path)))
  await assertFails(deleteDoc(registry))

  // Uncoupled journal update without registry increment fails
  await assertFails(updateDoc(journal, { content: 'v2', graphSourceGeneration: 2 }))

  // Update atomically
  batch = writeBatch(own)
  batch.update(registry, { incarnation, generation: 2, deleted: false })
  batch.update(journal, { content: 'v2', graphSourceGeneration: 2 })
  await assertSucceeds(batch.commit())
  assert.equal((await getDoc(journal)).data().graphSourceGeneration, 2)
  assert.equal((await getDoc(registry)).data().generation, 2)

  // Uncoupled journal delete fails
  await assertFails(deleteDoc(journal))

  // Delete atomically with tombstone
  batch = writeBatch(own)
  batch.update(registry, { incarnation, generation: 3, deleted: true })
  batch.delete(journal)
  await assertSucceeds(batch.commit())
  assert.equal((await getDoc(registry)).data().deleted, true)

  // Tombstone is immutable forever
  await assertFails(updateDoc(registry, { incarnation, generation: 4, deleted: false }))
  await assertFails(deleteDoc(registry))

  // Re-creating a deleted journal with the same doc ID is rejected
  const otherIncarnation = '22222222-2222-4222-8222-222222222222'
  await assertFails(setDoc(journal, {
    userId: owner, content: 'recreated',
    graphSourceIncarnation: incarnation, graphSourceGeneration: 1,
  }))
  batch = writeBatch(own)
  batch.set(registry, { incarnation: otherIncarnation, generation: 1, deleted: false })
  batch.set(journal, {
    userId: owner, content: 'recreated',
    graphSourceIncarnation: otherIncarnation, graphSourceGeneration: 1,
  })
  await assertFails(batch.commit())
})

test('chat messages require coupled parent chat + registry increment and chat deletion with tombstone + cleanup passes', async () => {
  const own = env.authenticatedContext(owner).firestore()
  const chatId = 'atomic-chat-1'
  const chat = doc(own, `chats/${chatId}`)
  const registry = doc(own, `userFacts/${owner}/graphSourceRegistry/chat_${chatId}`)
  const msg1 = doc(own, `chats/${chatId}/messages/m1`)
  const msg2 = doc(own, `chats/${chatId}/messages/m2`)
  const incarnation = '33333333-3333-4333-8333-333333333333'

  // Create chat atomically with registry
  let batch = writeBatch(own)
  batch.set(registry, { incarnation, generation: 1, deleted: false })
  batch.set(chat, {
    userId: owner, title: 'c1',
    graphSourceIncarnation: incarnation, graphSourceGeneration: 1,
  })
  await assertSucceeds(batch.commit())

  // Uncoupled message create without parent chat generation increment is rejected
  await assertFails(setDoc(msg1, { role: 'user', text: 'uncoupled' }))

  // Coupled message create with parent chat + registry increment passes
  batch = writeBatch(own)
  batch.update(registry, { incarnation, generation: 2, deleted: false })
  batch.update(chat, { graphSourceGeneration: 2 })
  batch.set(msg1, { role: 'user', text: 'hello' })
  await assertSucceeds(batch.commit())

  // Uncoupled message update is rejected
  await assertFails(updateDoc(msg1, { text: 'edited-uncoupled' }))

  // Coupled message update passes
  batch = writeBatch(own)
  batch.update(registry, { incarnation, generation: 3, deleted: false })
  batch.update(chat, { graphSourceGeneration: 3 })
  batch.update(msg1, { text: 'hello edited' })
  await assertSucceeds(batch.commit())

  // Add second message coupled
  batch = writeBatch(own)
  batch.update(registry, { incarnation, generation: 4, deleted: false })
  batch.update(chat, { graphSourceGeneration: 4 })
  batch.set(msg2, { role: 'assistant', text: 'hi' })
  await assertSucceeds(batch.commit())

  // Uncoupled message delete is rejected
  await assertFails(deleteDoc(msg1))

  // Coupled message delete (chat still live) passes
  batch = writeBatch(own)
  batch.update(registry, { incarnation, generation: 5, deleted: false })
  batch.update(chat, { graphSourceGeneration: 5 })
  batch.delete(msg1)
  await assertSucceeds(batch.commit())

  // Chat deletion with tombstone + remaining message cleanup passes
  batch = writeBatch(own)
  batch.update(registry, { incarnation, generation: 6, deleted: true })
  batch.delete(msg2)
  batch.delete(chat)
  await assertSucceeds(batch.commit())
  assert.equal((await getDoc(registry)).data().deleted, true)

  // Re-creating the deleted chat with the same doc ID is rejected
  batch = writeBatch(own)
  batch.set(registry, { incarnation, generation: 1, deleted: false })
  batch.set(chat, {
    userId: owner, title: 'recreated',
    graphSourceIncarnation: incarnation, graphSourceGeneration: 1,
  })
  await assertFails(batch.commit())
})

test('only the owner can read and mutate encrypted candidates', async () => {
  const own = env.authenticatedContext(owner).firestore()
  const foreign = env.authenticatedContext(other).firestore()
  const anonymous = env.unauthenticatedContext().firestore()
  await assertSucceeds(setDoc(doc(own, candidatePath), { sourceKey, payload: envelope }))
  await assertSucceeds(getDoc(doc(own, candidatePath)))
  await assertFails(setDoc(doc(own, candidatePath), { sourceKey, payload: { ...envelope, ct: "ZGVm" } }))
  await assertFails(getDoc(doc(foreign, candidatePath)))
  await assertFails(getDoc(doc(anonymous, candidatePath)))
  await assertFails(setDoc(doc(foreign, candidatePath), { sourceKey, payload: envelope }))
  await assertFails(deleteDoc(doc(foreign, candidatePath)))
})

test('rejects plaintext, malformed envelopes, invalid IDs and extra fields', async () => {
  const own = env.authenticatedContext(owner).firestore()
  await assertFails(setDoc(doc(own, candidatePath), { sourceKey, payload: 'private plaintext' }))
  await assertFails(setDoc(doc(own, candidatePath), { sourceKey, payload: { ...envelope, alg: 'none' } }))
  await assertFails(setDoc(doc(own, candidatePath), { sourceKey, payload: { ...envelope, iv: 'not-base64' } }))
  await assertFails(setDoc(doc(own, candidatePath), { sourceKey, payload: { ...envelope, ct: 'not base64!' } }))
  await assertFails(setDoc(doc(own, candidatePath), { sourceKey, payload: envelope, text: 'private plaintext' }))
  await assertFails(setDoc(doc(own, candidatePath), { sourceKey: 'journal:private', payload: envelope }))
  await assertFails(setDoc(doc(own, `userFacts/${owner}/graphCandidates/not-opaque`), { sourceKey, payload: envelope }))
})

test('owner can create but cannot remove encrypted deletion tombstones', async () => {
  const own = env.authenticatedContext(owner).firestore()
  const foreign = env.authenticatedContext(other).firestore()
  await assertSucceeds(setDoc(doc(own, tombstonePath), { payload: envelope }))
  await assertFails(getDoc(doc(foreign, tombstonePath)))
  await assertFails(setDoc(doc(foreign, tombstonePath), { payload: envelope }))
  await assertFails(setDoc(doc(own, tombstonePath), { payload: 'plaintext' }))
  await assertFails(deleteDoc(doc(own, tombstonePath)))
})

test('owner decisions and notes require encrypted envelopes and opaque IDs', async () => {
  const own = env.authenticatedContext(owner).firestore()
  const foreign = env.authenticatedContext(other).firestore()
  const id = '12345678-1234-1234-1234-123456789abc'
  const first = '11111111-1111-1111-1111-111111111111'
  const second = '22222222-2222-2222-2222-222222222222'
  for (const kind of ['graphOwnerIdentities', 'graphOwnerRelationships', 'graphOwnerNotes']) {
    const path = `userFacts/${owner}/${kind}/${id}`
    await assertSucceeds(setDoc(doc(own, path), { payload: envelope, etag: first, prior: '' }))
    await assertSucceeds(getDoc(doc(own, path)))
    await assertFails(getDoc(doc(foreign, path)))
    await assertFails(setDoc(doc(foreign, path), { payload: envelope, etag: second, prior: first }))
    await assertFails(setDoc(doc(own, path), { payload: 'private text', etag: second, prior: first }))
    await assertFails(setDoc(doc(own, path), { payload: envelope, etag: second, prior: first, name: 'private text' }))
    await assertFails(setDoc(doc(own, `userFacts/${owner}/${kind}/not-opaque`), { payload: envelope, etag: first, prior: '' }))
    await assertSucceeds(setDoc(doc(own, path), { payload: envelope, etag: second, prior: first }))
    await assertFails(setDoc(doc(own, path), { payload: envelope, etag: first, prior: first }))
    await assertFails(setDoc(doc(own, path), { payload: envelope, etag: second, prior: second }))
    await assertFails(deleteDoc(doc(own, path)))
  }
})

test('concurrent owner writes using the same prior etag cannot both commit', async () => {
  const firstClient = env.authenticatedContext(owner).firestore()
  const secondClient = env.authenticatedContext(owner).firestore()
  const path = `userFacts/${owner}/graphOwnerNotes/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa`
  const first = '11111111-1111-1111-1111-111111111111'
  const second = '22222222-2222-2222-2222-222222222222'
  const third = '33333333-3333-3333-3333-333333333333'
  await assertSucceeds(setDoc(doc(firstClient, path), { payload: envelope, etag: first, prior: '' }))
  const results = await Promise.allSettled([
    setDoc(doc(firstClient, path), { payload: envelope, etag: second, prior: first }),
    setDoc(doc(secondClient, path), { payload: envelope, etag: third, prior: first }),
  ])
  if (results.filter(result => result.status === 'fulfilled').length !== 1) {
    throw new Error('Expected exactly one concurrent prior-etag writer to commit')
  }
})

test('mapping refresh uses a CAS fence and consumption receipts are immutable', async () => {
  const own = env.authenticatedContext(owner).firestore()
  const foreign = env.authenticatedContext(other).firestore()
  const mention = doc(own, `userFacts/${owner}/graphOwnerMentionDecisions/${'f'.repeat(64)}`)
  const receipt = doc(own, `userFacts/${owner}/graphOwnerRelationDecisions/${'f'.repeat(64)}`)
  const first = '11111111-1111-1111-1111-111111111111'
  const second = '22222222-2222-2222-2222-222222222222'
  await assertSucceeds(setDoc(mention, { payload: envelope, etag: first, prior: '' }))
  await assertFails(getDoc(doc(foreign, mention.path)))
  await assertFails(setDoc(mention, { payload: envelope, etag: second, prior: '' }))
  await assertSucceeds(setDoc(mention, { payload: envelope, etag: second, prior: first }))
  await assertFails(setDoc(mention, { payload: envelope, etag: first, prior: first }))
  await assertFails(deleteDoc(mention))
  await assertSucceeds(setDoc(receipt, { payload: envelope }))
  await assertFails(setDoc(receipt, { payload: envelope }))
  await assertFails(deleteDoc(receipt))
})

test('rules cannot inspect AAD; rewritten-prior replay must be rejected by the client decryptor', async () => {
  const own = env.authenticatedContext(owner).firestore()
  const path = `userFacts/${owner}/graphOwnerNotes/bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb`
  const first = '11111111-1111-1111-1111-111111111111'
  const second = '22222222-2222-2222-2222-222222222222'
  await assertSucceeds(setDoc(doc(own, path), { payload: envelope, etag: first, prior: '' }))
  await assertSucceeds(setDoc(doc(own, path), { payload: envelope, etag: second, prior: first }))
  // Rules see only the opaque envelope and cannot validate its GCM AAD. A
  // key-holding owner can still cause denial of availability with a replay;
  // GraphOwnerObservationTests verifies the client rejects the modified prior.
  await assertSucceeds(setDoc(doc(own, path), { payload: envelope, etag: first, prior: second }))
})

test('transaction retries and rejects concurrent journal edit/delete, candidate tombstone and endpoint change', async () => {
  // This verifies Firestore transaction conflicts and the rule boundary using
  // synthetic records; the separate Swift integration tests exercise decoding.
  const reader = env.authenticatedContext(owner).firestore()
  const writer = env.authenticatedContext(owner).firestore()
  const tag1 = '11111111-1111-1111-1111-111111111111'
  const tag2 = '22222222-2222-2222-2222-222222222222'
  for (const [i, mutation] of ['edit', 'delete', 'tombstone', 'endpoint'].entries()) {
    const suffix = String(i + 1).padStart(12, '0')
    const sourceId = `synthetic-race-${i}`
    const source = `journals/${sourceId}`
    const sourceRegistry = `userFacts/${owner}/graphSourceRegistry/journal_${sourceId}`
    const sourceIncarnation = `cccccccc-cccc-4ccc-8ccc-${suffix}`
    const fact = `userFacts/${owner}/facts/synthetic-race-${i}`
    const candidate = `userFacts/${owner}/graphCandidates/${String(i + 1).repeat(64)}`
    const tombstone = `userFacts/${owner}/graphCandidateTombstones/${String(i + 5).repeat(64)}`
    const identity = `userFacts/${owner}/graphOwnerIdentities/aaaaaaaa-aaaa-aaaa-aaaa-${suffix}`
    const relationship = `userFacts/${owner}/graphOwnerRelationships/bbbbbbbb-bbbb-bbbb-bbbb-${suffix}`
    const initBatch = writeBatch(writer)
    initBatch.set(doc(writer, sourceRegistry), { incarnation: sourceIncarnation, generation: 1, deleted: false })
    initBatch.set(doc(writer, source), {
      userId: owner, content: 'synthetic-before',
      graphSourceIncarnation: sourceIncarnation, graphSourceGeneration: 1,
    })
    await initBatch.commit()
    await setDoc(doc(writer, fact), { status: 'active' })
    await setDoc(doc(writer, candidate), { sourceKey: String(i + 5).repeat(64), payload: envelope })
    await setDoc(doc(writer, identity), { payload: envelope, etag: tag1, prior: '' })
    let signalRead, releaseRead
    const readComplete = new Promise(resolve => { signalRead = resolve })
    const release = new Promise(resolve => { releaseRead = resolve })
    let attempts = 0
    const acceptance = runTransaction(reader, async transaction => {
      const [journal, assertion, suggestion, marker, endpoint] = await Promise.all([
        transaction.get(doc(reader, source)), transaction.get(doc(reader, fact)),
        transaction.get(doc(reader, candidate)), transaction.get(doc(reader, tombstone)),
        transaction.get(doc(reader, identity)),
      ])
      if (attempts++ === 0) { signalRead(); await release }
      if (!journal.exists() || journal.data().content !== 'synthetic-before' || !assertion.exists()
          || !suggestion.exists() || marker.exists() || !endpoint.exists() || endpoint.data().etag !== tag1) {
        throw new Error('stale proof')
      }
      transaction.set(doc(reader, relationship), { payload: envelope, etag: tag1, prior: '' })
    })
    try {
      await Promise.race([readComplete, new Promise((_, reject) => setTimeout(() => reject(new Error('transaction did not reach barrier')), 10000))])
      if (mutation === 'edit') {
        const b = writeBatch(writer)
        b.update(doc(writer, sourceRegistry), { incarnation: sourceIncarnation, generation: 2, deleted: false })
        b.update(doc(writer, source), { content: 'synthetic-after', graphSourceGeneration: 2 })
        await b.commit()
      }
      if (mutation === 'delete') {
        const b = writeBatch(writer)
        b.update(doc(writer, sourceRegistry), { incarnation: sourceIncarnation, generation: 2, deleted: true })
        b.delete(doc(writer, source))
        await b.commit()
      }
      if (mutation === 'tombstone') await setDoc(doc(writer, tombstone), { payload: envelope })
      if (mutation === 'endpoint') await setDoc(doc(writer, identity), { payload: envelope, etag: tag2, prior: tag1 })
    } finally {
      releaseRead()
    }
    // Deleted owner-scoped journals may fail at the rules read before the
    // client can inspect `exists()`. Both denial and a stale-proof exception
    // must prevent the relationship write.
    await assert.rejects(acceptance)
    assert.equal((await getDoc(doc(reader, relationship))).exists(), false)
  }
})
