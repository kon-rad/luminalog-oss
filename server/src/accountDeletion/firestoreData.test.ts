import { describe, expect, it } from 'vitest'
import { deleteOwnedFirestoreData, deletionFirestoreManifest, verifyOwnedFirestoreDataAbsent } from './firestoreData'

function fixture() {
  const records = new Map<string, Record<string, string>>([
    ['courseBadges/class-a/participants/alice', { answer: 'private' }],
    ['courseBadges/class-a/participants/bob', { answer: 'other' }],
    ['courseBadgeTokens/token-a', { uid: 'alice' }],
    ['courseBadgeTokens/token-b', { uid: 'bob' }],
    ['revenuecatEvents/event-a', { uid: 'alice' }],
    ['revenuecatEvents/event-b', { uid: 'bob' }],
  ])
  const ref = (path: string): any => ({
    path,
    collection: (name: string) => coll(`${path}/${name}`),
    get: async () => ({ exists: records.has(path), get: (field: string) => records.get(path)?.[field] }),
    listCollections: async () => [],
  })
  const coll = (path: string): any => ({
    doc: (id: string) => ref(`${path}/${id}`),
    listDocuments: async () => path === 'courseBadges' ? [ref('courseBadges/class-a')] : [],
    limit: () => ({ get: async () => ({ size: 0, docs: [] }) }),
    where: (field: string, _op: string, value: string) => ({
      limit: () => ({ get: async () => {
        const docs = [...records].filter(([key, row]) => key.startsWith(`${path}/`) && key.split('/').length === 2 && row[field] === value).map(([key]) => ({ ref: ref(key) }))
        return { empty: !docs.length, docs }
      } }),
    }),
  })
  const db: any = {
    collection: coll,
    recursiveDelete: async (doc: any) => { for (const key of records.keys()) if (key === doc.path || key.startsWith(`${doc.path}/`)) records.delete(key) },
  }
  return { db, records }
}

describe('Firestore account data manifest', () => {
  it('includes account-owned billing event and course token metadata', () => {
    const { queries } = deletionFirestoreManifest('_dev')
    expect(queries).toContainEqual({ collection: 'courseBadgeTokens', ownerField: 'uid' })
    expect(queries).toContainEqual({ collection: 'revenuecatEvents', ownerField: 'uid' })
  })
  it('includes the AI allowance account, its grants and the usage records', () => {
    const { roots, queries } = deletionFirestoreManifest('_dev')
    expect(roots).toContain('creditAccounts')
    expect(queries).toContainEqual({ collection: 'usageEvents', ownerField: 'uid' })
    expect(queries).toContainEqual({ collection: 'creditGrants', ownerField: 'uid' })
  })
  it('removes the account participant and owned metadata while preserving another user', async () => {
    const { db, records } = fixture()
    expect(await verifyOwnedFirestoreDataAbsent(db, 'alice', '_dev')).toBe(false)
    await deleteOwnedFirestoreData(db, 'alice', '_dev')
    expect(await verifyOwnedFirestoreDataAbsent(db, 'alice', '_dev')).toBe(true)
    expect(records.has('courseBadges/class-a/participants/alice')).toBe(false)
    expect(records.has('courseBadgeTokens/token-a')).toBe(false)
    expect(records.has('revenuecatEvents/event-a')).toBe(false)
    expect(records.has('courseBadges/class-a/participants/bob')).toBe(true)
    expect(records.has('courseBadgeTokens/token-b')).toBe(true)
    expect(records.has('revenuecatEvents/event-b')).toBe(true)
  })
})
