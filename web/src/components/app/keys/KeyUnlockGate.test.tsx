// @vitest-environment jsdom
import { fireEvent, render, screen, cleanup } from '@testing-library/react'
import { afterEach, expect, it, vi } from 'vitest'
import KeyUnlockGate from './KeyUnlockGate'

const state = vi.hoisted(() => ({ kind: 'needsRecoveryCode', signOut: vi.fn(), unlock: vi.fn() }))
vi.mock('@/lib/auth-context', () => ({ useAuth: () => ({ signOut: state.signOut, user: { email: 'test@example.org' } }) }))
vi.mock('@/lib/session/session-context', () => ({ useSession: () => ({
  keyState: { kind: state.kind, failedAttempt: false, message: 'Unavailable', code: 'AAAA-BBBB-CCCC-DDDD-EEEE-FFFF-GGGG-HHHH-JJJJ-KKKK-MMMM-NNNN-PPPP' },
  unlockWithCode: state.unlock,
}) }))
vi.mock('@/components/app/Splash', () => ({ default: () => null }))
afterEach(() => { cleanup(); vi.restoreAllMocks(); vi.clearAllMocks() })

it.each(['needsRecoveryCode', 'needsIOSSetup', 'failed'])('allows sign out without a key from %s', kind => {
  state.kind = kind
  render(<KeyUnlockGate>Private journal</KeyUnlockGate>)
  expect(screen.queryByText('Private journal')).toBeNull()
  fireEvent.click(screen.getByRole('button', { name: 'Sign out' }))
  expect(state.signOut).toHaveBeenCalledOnce()
  expect(state.unlock).not.toHaveBeenCalled()
})

it('allows retry after sign-out fails', async () => {
  state.kind = 'needsRecoveryCode'
  state.signOut.mockRejectedValueOnce(new Error())
  render(<KeyUnlockGate>Private journal</KeyUnlockGate>)
  fireEvent.click(screen.getByText('Sign out'))
  await screen.findByText('Could not sign out. Try again.')
  fireEvent.click(screen.getByText('Sign out'))
  expect(state.signOut).toHaveBeenCalledTimes(2)
})

it('warns before leaving a new recovery code', () => {
  state.kind = 'showingRecoveryCode'
  vi.spyOn(window, 'confirm').mockReturnValue(false)
  render(<KeyUnlockGate>Private journal</KeyUnlockGate>)
  fireEvent.click(screen.getByText('Sign out'))
  expect(window.confirm).toHaveBeenCalledOnce()
  expect(state.signOut).not.toHaveBeenCalled()
})
