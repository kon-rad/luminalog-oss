import { describe, it, expect, vi } from 'vitest'
const state = vi.hoisted(() => ({ marker: true, writes: [] as string[] }))
vi.mock('../middleware/firebaseAuth', () => ({ db: {
  collection: (name: string) => ({ doc: (id: string) => ({ path: `${name}/${id}` }) }),
  runTransaction: (fn: any) => fn({
    get: async (ref: any) => ({ exists: ref.path.startsWith('accountDeletionMarkers/') && state.marker, data: () => ({}) }),
    set: (ref: any) => state.writes.push(ref.path), delete: (ref: any) => state.writes.push(ref.path),
  }),
} }))
import { firestoreUsernameStore } from './username'
describe('username deletion marker', () => {
  it('does not recreate the profile or claim', async () => {
    const result = await firestoreUsernameStore.claim('uid', 'sample', new Date())
    expect(result).toMatchObject({ ok: false, status: 403 })
    expect(state.writes).toEqual([])
  })
})
