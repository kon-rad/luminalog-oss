// @vitest-environment jsdom
import { afterEach, beforeEach, expect, it, vi } from 'vitest'
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react'

const mocks = vi.hoisted(() => ({ post: vi.fn(), popup: vi.fn(), credential: vi.fn(), clearSlot: vi.fn(), clearDEK: vi.fn(), currentUser: { uid: 'owner' }, wallet: { publicKey: null as any, signMessage: null as any } }))
vi.mock('@/lib/crypto/keys/browserSlot', () => ({ clearSlotVerified: mocks.clearSlot }))
vi.mock('@/lib/crypto/dek', () => ({ clearDEK: mocks.clearDEK }))
vi.mock('@solana/wallet-adapter-react', () => ({ useWallet: () => mocks.wallet }))
vi.mock('@/lib/firebase', () => ({ auth: { get currentUser() { return mocks.currentUser } }, googleProvider: {}, appleProvider: {} }))
vi.mock('@/lib/auth-context', () => ({ useAuth: () => ({ user: null }) }))
vi.mock('firebase/auth', () => ({
  EmailAuthProvider: { credential: (...args: unknown[]) => ({ args }) },
  reauthenticateWithCredential: mocks.credential,
  reauthenticateWithPopup: mocks.popup,
}))
import { AccountDeletion } from './DeleteAccountCard'
const user = { uid: 'owner', email: 'synthetic@example.invalid', providerData: [{ providerId: 'google.com' }], getIdToken: vi.fn().mockResolvedValue('synthetic-token') } as any
beforeEach(() => { window.localStorage.clear(); vi.clearAllMocks(); mocks.popup.mockResolvedValue(undefined); mocks.wallet = { publicKey: null, signMessage: null }; mocks.currentUser = { uid: 'owner' }; mocks.post.mockResolvedValue({ ok: true, json: async () => ({ status: 'pending', receipt: 'a'.repeat(43) }) }); vi.stubGlobal('fetch', mocks.post) })
afterEach(() => { cleanup(); vi.useRealTimers(); vi.unstubAllGlobals() })

it('fails closed while the backend is not ready', () => {
  render(<AccountDeletion user={user} enabled={false} />)
  expect(screen.queryByRole('button', { name: 'Delete account' })).toBeNull()
  expect(screen.getByText(/currently unavailable/)).toBeTruthy()
  expect(mocks.post).not.toHaveBeenCalled()
})

it('requires explicit confirmation and fresh authentication before requesting deletion', async () => {
  render(<AccountDeletion user={user} enabled />)
  fireEvent.click(screen.getByRole('button', { name: 'Delete account' }))
  const submit = screen.getByRole('button', { name: 'Verify and delete account' }) as HTMLButtonElement
  expect(submit.disabled).toBe(true)
  fireEvent.click(screen.getByRole('checkbox'))
  fireEvent.click(submit)
  await waitFor(() => expect(mocks.post).toHaveBeenCalledWith('/api/account/deletion', expect.objectContaining({ method: 'POST', headers: { authorization: 'Bearer synthetic-token' } })))
  expect(mocks.popup).toHaveBeenCalledOnce()
  expect(user.getIdToken).toHaveBeenCalledWith(true)
  expect(screen.getByRole('status').textContent).toMatch(/in progress/)
  expect(screen.queryByText(/deletion is complete/)).toBeNull()
})

it('never requests deletion if reauthentication fails', async () => {
  mocks.popup.mockRejectedValue(new Error('cancelled'))
  render(<AccountDeletion user={user} enabled />)
  fireEvent.click(screen.getByRole('button', { name: 'Delete account' }))
  fireEvent.click(screen.getByRole('checkbox'))
  fireEvent.click(screen.getByRole('button', { name: 'Verify and delete account' }))
  await waitFor(() => expect(screen.getByRole('alert')).toBeTruthy())
  expect(mocks.post).not.toHaveBeenCalled()
})

it('requires support for an unsupported sign-in provider', () => {
  render(<AccountDeletion user={{ ...user, providerData: [{ providerId: 'unsupported' }] }} enabled />)
  fireEvent.click(screen.getByRole('button', { name: 'Delete account' }))
  expect(screen.getByText(/cannot be verified here/)).toBeTruthy()
})


it('checks status and clears only the current account key after confirmed completion', async () => {
  vi.useFakeTimers({ shouldAdvanceTime: true })
  mocks.clearSlot.mockResolvedValue(undefined)
  mocks.post.mockResolvedValueOnce({ ok: true, json: async () => ({ status: 'pending', receipt: 'a'.repeat(43) }) })
    .mockResolvedValueOnce({ ok: true, json: async () => ({ status: 'completed' }) })
  window.localStorage.setItem('argo:ai-settings:owner', 'owner')
  window.localStorage.setItem('argo:ai-settings:other', 'other')
  render(<AccountDeletion user={user} enabled />)
  fireEvent.click(screen.getByRole('button', { name: 'Delete account' }))
  fireEvent.click(screen.getByRole('checkbox'))
  fireEvent.click(screen.getByRole('button', { name: 'Verify and delete account' }))
  await waitFor(() => expect(screen.getByRole('status').textContent).toMatch(/in progress/))
  await act(async () => { await vi.advanceTimersByTimeAsync(10_000) })
  expect(screen.getByRole('status').textContent).toMatch(/complete/)
  expect(mocks.clearSlot).toHaveBeenCalledWith('owner')
  expect(mocks.clearDEK).toHaveBeenCalledOnce()
  expect(window.localStorage.getItem('argo:ai-settings:owner')).toBeNull()
  expect(window.localStorage.getItem('argo:ai-settings:other')).toBe('other')
})

it('cleans only the deleted account browser key after an account switch', async () => {
  vi.useFakeTimers({ shouldAdvanceTime: true })
  mocks.post.mockResolvedValueOnce({ ok: true, json: async () => ({ status: 'pending', receipt: 'a'.repeat(43) }) })
    .mockResolvedValueOnce({ ok: true, json: async () => ({ status: 'completed' }) })
  render(<AccountDeletion user={user} enabled />)
  fireEvent.click(screen.getByRole('button', { name: 'Delete account' }))
  fireEvent.click(screen.getByRole('checkbox'))
  fireEvent.click(screen.getByRole('button', { name: 'Verify and delete account' }))
  await waitFor(() => expect(screen.getByRole('status').textContent).toMatch(/in progress/))
  mocks.currentUser = { uid: 'other' }
  await act(async () => { await vi.advanceTimersByTimeAsync(10_000) })
  expect(mocks.clearSlot).toHaveBeenCalledWith('owner')
  expect(mocks.clearDEK).not.toHaveBeenCalled()
})


it('requests a same-account Solana proof before deleting a wallet account', async () => {
  const signMessage = vi.fn().mockResolvedValue(new Uint8Array([1, 2, 3]))
  mocks.wallet = { publicKey: { toBase58: () => 'fixture-wallet-address' }, signMessage }
  mocks.post.mockReset()
  mocks.post.mockResolvedValueOnce({ ok: true, json: async () => ({ nonce: 'fixture-nonce' }) })
    .mockResolvedValueOnce({ ok: true, json: async () => ({ deletionProof: 'one-use-proof' }) })
    .mockResolvedValueOnce({ ok: true, json: async () => ({ status: 'pending', receipt: 'a'.repeat(43) }) })
  render(<AccountDeletion user={{ ...user, providerData: [] }} enabled />)
  fireEvent.click(screen.getByRole('button', { name: 'Delete account' }))
  fireEvent.click(screen.getByRole('checkbox'))
  fireEvent.click(screen.getByRole('button', { name: 'Verify and delete account' }))
  await waitFor(() => expect(screen.getByRole('status').textContent).toMatch(/in progress/))
  expect(signMessage).toHaveBeenCalledOnce()
  expect(mocks.post).toHaveBeenNthCalledWith(2, '/api/auth/siws/reauth', expect.objectContaining({ method: 'POST' }))
  expect(mocks.post).toHaveBeenNthCalledWith(3, '/api/account/deletion', expect.objectContaining({ body: JSON.stringify({ deletionProof: 'one-use-proof' }) }))
})

it('does not start wallet deletion when verification fails', async () => {
  mocks.wallet = { publicKey: { toBase58: () => 'fixture-wallet-address' }, signMessage: vi.fn().mockResolvedValue(new Uint8Array([1])) }
  mocks.post.mockReset()
  mocks.post.mockResolvedValueOnce({ ok: true, json: async () => ({ nonce: 'fixture-nonce' }) }).mockResolvedValueOnce({ ok: false })
  render(<AccountDeletion user={{ ...user, providerData: [] }} enabled />)
  fireEvent.click(screen.getByRole('button', { name: 'Delete account' }))
  fireEvent.click(screen.getByRole('checkbox'))
  fireEvent.click(screen.getByRole('button', { name: 'Verify and delete account' }))
  await waitFor(() => expect(screen.getByRole('alert')).toBeTruthy())
  expect(mocks.post).toHaveBeenCalledTimes(2)
})
