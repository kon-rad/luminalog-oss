// @vitest-environment jsdom
import { beforeEach, afterEach, describe, expect, it, vi } from 'vitest'
const mocks = vi.hoisted(() => ({ clear: vi.fn(), dek: vi.fn(), currentUser: null as null | { uid: string } }))
vi.mock('@/lib/firebase', () => ({ auth: { get currentUser() { return mocks.currentUser } } }))
vi.mock('@/lib/crypto/keys/browserSlot', () => ({ clearSlotVerified: mocks.clear }))
vi.mock('@/lib/crypto/dek', () => ({ clearDEK: mocks.dek }))
import { recoverDeletionReceipts, saveDeletionReceipt } from './recovery'
const receipt = 'b'.repeat(43)
beforeEach(() => { localStorage.clear(); vi.clearAllMocks(); mocks.currentUser = null })
afterEach(() => vi.unstubAllGlobals())

describe('account deletion receipt recovery', () => {
  it('resumes after logout and deletes only the bound browser slot', async () => {
    saveDeletionReceipt('alice', receipt)
    localStorage.setItem('argo:ai-settings:alice', 'fixture')
    localStorage.setItem('argo:ai-settings:bob', 'keep')
    const fetcher = vi.fn().mockResolvedValue({ ok: true, json: async () => ({ status: 'completed' }) })
    vi.stubGlobal('fetch', fetcher)
    await recoverDeletionReceipts()
    expect(fetcher).toHaveBeenCalledWith('/api/account/deletion', expect.objectContaining({ headers: { 'X-Deletion-Receipt': receipt } }))
    expect(mocks.clear).toHaveBeenCalledWith('alice')
    expect(mocks.dek).not.toHaveBeenCalled()
    expect(localStorage.getItem('argo:ai-settings:alice')).toBeNull()
    expect(localStorage.getItem('argo:ai-settings:bob')).toBe('keep')
    expect(localStorage.getItem('argo:account-deletion-receipt:alice')).toBeNull()
  })
  it('retains receipt and retries when browser key removal fails', async () => {
    saveDeletionReceipt('alice', receipt)
    mocks.clear.mockRejectedValueOnce(new Error('indexedDB unavailable'))
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue({ ok: true, json: async () => ({ status: 'completed' }) }))
    await recoverDeletionReceipts()
    expect(localStorage.getItem('argo:account-deletion-receipt:alice')).toBe(receipt)
  })
  it('keeps pending receipts and rejects invalid tokens', async () => {
    expect(() => saveDeletionReceipt('alice', 'bad')).toThrow()
    saveDeletionReceipt('alice', receipt)
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue({ ok: true, json: async () => ({ status: 'pending' }) }))
    await recoverDeletionReceipts()
    expect(localStorage.getItem('argo:account-deletion-receipt:alice')).toBe(receipt)
    expect(mocks.clear).not.toHaveBeenCalled()
  })
})
