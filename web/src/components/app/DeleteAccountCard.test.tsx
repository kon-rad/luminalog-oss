// @vitest-environment jsdom
import { afterEach, beforeEach, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react'

const mocks = vi.hoisted(() => ({ post: vi.fn(), popup: vi.fn(), credential: vi.fn(), currentUser: { uid: 'owner' } }))
vi.mock('@/lib/firebase', () => ({ auth: { get currentUser() { return mocks.currentUser } }, googleProvider: {}, appleProvider: {} }))
vi.mock('@/lib/auth-context', () => ({ useAuth: () => ({ user: null }) }))
vi.mock('firebase/auth', () => ({
  EmailAuthProvider: { credential: (...args: unknown[]) => ({ args }) },
  reauthenticateWithCredential: mocks.credential,
  reauthenticateWithPopup: mocks.popup,
}))
import { AccountDeletion } from './DeleteAccountCard'
const user = { uid: 'owner', email: 'synthetic@example.invalid', providerData: [{ providerId: 'google.com' }], getIdToken: vi.fn().mockResolvedValue('synthetic-token') } as any
beforeEach(() => { vi.clearAllMocks(); mocks.currentUser = { uid: 'owner' }; mocks.post.mockResolvedValue({ ok: true, json: async () => ({ status: 'pending' }) }); vi.stubGlobal('fetch', mocks.post) })
afterEach(() => { cleanup(); vi.unstubAllGlobals() })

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
  render(<AccountDeletion user={{ ...user, providerData: [] }} enabled />)
  fireEvent.click(screen.getByRole('button', { name: 'Delete account' }))
  expect(screen.getByText(/cannot be verified here/)).toBeTruthy()
})
