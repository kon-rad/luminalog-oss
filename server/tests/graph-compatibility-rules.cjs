// Requires local Auth and Firestore emulators. Uses synthetic documents only.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const project = 'demo-argo-graph-compat'
const firestore = `http://127.0.0.1:19380/v1/projects/${project}/databases/(default)/documents`
async function account() {
  const r = await fetch('http://127.0.0.1:19399/identitytoolkit.googleapis.com/v1/accounts:signUp?key=emulator', {
    method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ returnSecureToken: true }),
  })
  assert.equal(r.status, 200)
  return r.json()
}
async function request(method, path, token, fields) {
  const r = await fetch(`${firestore}/${path}`, { method, headers: {
    Authorization: `Bearer ${token}`, 'Content-Type': 'application/json',
  }, ...(fields ? { body: JSON.stringify({ fields }) } : {}) })
  return r.status
}
const string = v => ({ stringValue: v })
const integer = v => ({ integerValue: String(v) })
const boolean = v => ({ booleanValue: v })

test('legacy and persona writes remain permitted; graph data stays owner-scoped', async () => {
  const owner = await account(), other = await account()
  const journal = `journals/fixture-${owner.localId}`
  assert.equal(await request('PATCH', journal, owner.idToken, { userId: string(owner.localId) }), 200)
  assert.equal(await request('PATCH', journal, owner.idToken, { userId: string(owner.localId), title: string('fixture') }), 200)
  assert.equal(await request('GET', journal, other.idToken), 403)
  const chat = `personaChats_dev/fixture-${owner.localId}`
  assert.equal(await request('PATCH', chat, owner.idToken, { userId: string(owner.localId) }), 200)
  assert.equal(await request('PATCH', `${chat}/messages/message`, owner.idToken, { text: string('synthetic') }), 200)
  assert.equal(await request('GET', chat, other.idToken), 403)
  const registry = `userFacts/${owner.localId}/graphSourceRegistry/journal_fixture`
  const incarnation = '11111111-1111-4111-8111-111111111111'
  const fields = generation => ({ incarnation: string(incarnation), generation: integer(generation), deleted: boolean(false) })
  assert.equal(await request('PATCH', registry, owner.idToken, fields(1)), 200)
  assert.equal(await request('GET', registry, other.idToken), 403)
  assert.equal(await request('PATCH', registry, owner.idToken, fields(3)), 403)
  assert.equal(await request('PATCH', registry, owner.idToken, fields(2)), 200)
  assert.equal(await request('DELETE', registry, owner.idToken), 403)
})

test('graph records require encrypted envelopes and owner access', async () => {
  const owner = await account(), other = await account()
  const envelope = { mapValue: { fields: {
    v: integer(1), alg: string('A256GCM'), iv: string('A'.repeat(16)),
    ct: string('YWJj'), tag: string('A'.repeat(22) + '=='),
  } } }
  const candidate = `userFacts/${owner.localId}/graphCandidates/${'a'.repeat(64)}`
  const fields = { sourceKey: string('b'.repeat(64)), payload: envelope }
  assert.equal(await request('PATCH', candidate, owner.idToken, fields), 200)
  assert.equal(await request('GET', candidate, other.idToken), 403)
  assert.equal(await request('PATCH', `userFacts/${owner.localId}/graphCandidates/${'c'.repeat(64)}`, owner.idToken,
    { sourceKey: string('b'.repeat(64)), payload: string('plaintext') }), 403)
  const identity = `userFacts/${owner.localId}/graphOwnerIdentities/11111111-1111-4111-8111-111111111111`
  const ownerFields = { payload: envelope, etag: string('22222222-2222-4222-8222-222222222222'), prior: string('') }
  assert.equal(await request('PATCH', identity, owner.idToken, ownerFields), 200)
  assert.equal(await request('GET', identity, other.idToken), 403)
  assert.equal(await request('DELETE', identity, owner.idToken), 403)
})
