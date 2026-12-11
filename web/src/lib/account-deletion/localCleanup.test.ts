// @vitest-environment jsdom
import { beforeEach, expect, it, vi } from 'vitest'
const mocks = vi.hoisted(() => ({ clearSlot: vi.fn(), clearDEK: vi.fn() }))
vi.mock('@/lib/crypto/keys/browserSlot', () => ({ clearSlotVerified: mocks.clearSlot }))
vi.mock('@/lib/crypto/dek', () => ({ clearDEK: mocks.clearDEK }))
import { clearLocalAccountData } from './localCleanup'

beforeEach(() => { window.localStorage.clear(); vi.clearAllMocks(); mocks.clearSlot.mockResolvedValue(undefined) })

it('clears only the deleted account key, settings and in-memory DEK', async () => {
  window.localStorage.setItem('argo:ai-settings:owner', 'x')
  window.localStorage.setItem('argo:ai-settings:other', 'y')
  await clearLocalAccountData('owner', 'owner')
  expect(mocks.clearSlot).toHaveBeenCalledWith('owner')
  expect(mocks.clearDEK).toHaveBeenCalledOnce()
  expect(window.localStorage.getItem('argo:ai-settings:owner')).toBeNull()
  expect(window.localStorage.getItem('argo:ai-settings:other')).toBe('y')
})

it('leaves the in-memory DEK alone when another account is signed in', async () => {
  await clearLocalAccountData('owner', 'other')
  expect(mocks.clearDEK).not.toHaveBeenCalled()
})
