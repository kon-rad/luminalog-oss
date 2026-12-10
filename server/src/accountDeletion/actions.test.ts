import { describe, expect, it, vi } from 'vitest'
import { createDeletionActions, type AccountDeletionDependencies } from './actions'

function fixture() {
  const f = () => vi.fn(async (_uid: string) => {})
  return { assertOperationsDrained: f(), markRevenueCat: f(), deleteCardGame: f(), deleteFirestore: f(),
    deleteVectors: f(), deleteMedia: f(), verifyFirestore: vi.fn(async (): Promise<boolean> => true), deleteIdentity: f() } satisfies AccountDeletionDependencies
}
describe('account deletion concrete action composition', () => {
  it('drains before every action and verifies data before auth deletion', async () => {
    const d = fixture(), actions = createDeletionActions(d)
    await actions.delete_firestore('alice')
    expect(d.assertOperationsDrained).toHaveBeenCalledWith('alice')
    expect(d.deleteCardGame).toHaveBeenCalledWith('alice')
    expect(d.deleteFirestore).toHaveBeenCalledWith('alice')
    await actions.verify_stores('alice')
    expect(d.verifyFirestore).toHaveBeenCalledWith('alice')
    expect(d.deleteVectors).toHaveBeenCalledWith('alice')
    expect(d.deleteMedia).toHaveBeenCalledWith('alice')
    expect(d.deleteIdentity).not.toHaveBeenCalled()
  })
  it('stops all destructive writes if a lease or verification remains', async () => {
    const d = fixture(), actions = createDeletionActions(d)
    d.assertOperationsDrained.mockRejectedValueOnce(new Error('lease'))
    await expect(actions.delete_firestore('alice')).rejects.toThrow('lease')
    expect(d.deleteFirestore).not.toHaveBeenCalled()
    d.verifyFirestore.mockResolvedValueOnce(false)
    await expect(actions.verify_stores('alice')).rejects.toThrow('remains')
    expect(d.deleteIdentity).not.toHaveBeenCalled()
  })
})
