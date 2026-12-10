'use client'

import { useState } from 'react'
import { EmailAuthProvider, reauthenticateWithCredential, reauthenticateWithPopup, type User } from 'firebase/auth'
import { auth, googleProvider, appleProvider } from '@/lib/firebase'
import { useAuth } from '@/lib/auth-context'
import { ACCOUNT_DELETION_AVAILABLE } from '@/lib/account-deletion/availability'

type DeletionStatus = 'pending' | 'running' | 'waiting' | 'completed' | 'failed'

export default function DeleteAccountCard() {
  const { user } = useAuth()
  return user ? <AccountDeletion user={user} enabled={ACCOUNT_DELETION_AVAILABLE} /> : null
}

export function AccountDeletion({ user, enabled }: { user: User; enabled: boolean }) {
  const [confirming, setConfirming] = useState(false)
  const [confirmed, setConfirmed] = useState(false)
  const [password, setPassword] = useState('')
  const [busy, setBusy] = useState(false)
  const [status, setStatus] = useState<DeletionStatus | null>(null)
  const [error, setError] = useState('')
  const providers = user.providerData.map(provider => provider.providerId)
  const provider = providers.includes('password') ? 'password'
    : providers.includes('google.com') ? 'google.com'
    : providers.includes('apple.com') ? 'apple.com' : null

  async function submit() {
    if (!enabled || !confirmed || busy || !provider) return
    setBusy(true); setError('')
    try {
      if (auth.currentUser?.uid !== user.uid) throw new Error('Account changed. Please try again.')
      if (provider === 'password') {
        if (!user.email || !password) throw new Error('Enter your password to continue.')
        await reauthenticateWithCredential(user, EmailAuthProvider.credential(user.email, password))
      } else {
        await reauthenticateWithPopup(user, provider === 'google.com' ? googleProvider : appleProvider)
      }
      setPassword('')
      if (auth.currentUser?.uid !== user.uid) throw new Error('Account changed. Please try again.')
      const token = await user.getIdToken(true)
      if (auth.currentUser?.uid !== user.uid) throw new Error('Account changed. Please try again.')
      const response = await fetch('/api/account/deletion', { method: 'POST', headers: { authorization: `Bearer ${token}` }, cache: 'no-store' })
      if (!response.ok) throw new Error('Could not start deletion.')
      const result = await response.json() as { status: DeletionStatus }
      if (!['pending', 'running', 'waiting', 'completed', 'failed'].includes(result.status)) throw new Error('Could not confirm the request status.')
      setStatus(result.status)
    } catch {
      setError('Could not start account deletion. Please try again or contact support.')
    } finally {
      setPassword(''); setBusy(false)
    }
  }

  return <section className="card flex flex-col gap-3 p-4">
    <h2 className="text-sm font-semibold uppercase tracking-wide" style={{ color: 'var(--text2)' }}>Delete account</h2>
    {!enabled ? <p className="text-sm" style={{ color: 'var(--text2)' }}>Account deletion is currently unavailable on the web. Please contact support for help.</p>
      : status ? <p role="status" className="text-sm">{status === 'completed' ? 'Your account deletion is complete.' : status === 'failed' ? 'Deletion needs attention. Please contact support.' : 'Your deletion request is in progress. Data removal has not yet been confirmed.'}</p>
      : !confirming ? <button type="button" onClick={() => setConfirming(true)} style={{ color: 'var(--danger)' }}>Delete account</button>
      : <>
        <p className="text-sm">Your Argo account and journal data will no longer be available. This cannot be undone. Your RevenueCat billing record is retained; manage any subscription separately with your store.</p>
        <label className="text-sm"><input type="checkbox" checked={confirmed} onChange={e => setConfirmed(e.target.checked)} /> I understand that my Argo data will no longer be available.</label>
        {provider === 'password' && <label className="text-sm">Password<input type="password" autoComplete="current-password" value={password} onChange={e => setPassword(e.target.value)} /></label>}
        {!provider && <p className="text-sm">This sign-in method cannot be verified here yet. Contact support for help.</p>}
        {error && <p role="alert" className="text-sm">{error}</p>}
        <button type="button" disabled={!confirmed || !provider || busy || (provider === 'password' && !password)} onClick={() => void submit()} style={{ color: 'var(--danger)' }}>{busy ? 'Starting…' : 'Verify and delete account'}</button>
        <button type="button" disabled={busy} onClick={() => { setConfirming(false); setConfirmed(false); setPassword('') }}>Cancel</button>
      </>}
  </section>
}
