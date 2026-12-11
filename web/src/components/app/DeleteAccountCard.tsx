'use client'

import { useEffect, useState } from 'react'
import { useWallet } from '@solana/wallet-adapter-react'
import bs58 from 'bs58'
import { buildSiwsMessage } from '@/lib/wallet/siwsMessage'
import { EmailAuthProvider, reauthenticateWithCredential, reauthenticateWithPopup, type User } from 'firebase/auth'
import { auth, googleProvider, appleProvider } from '@/lib/firebase'
import { useAuth } from '@/lib/auth-context'
import { ACCOUNT_DELETION_AVAILABLE } from '@/lib/account-deletion/availability'
import { deletionCleanupCompleted, recoverDeletionReceipts, saveDeletionReceipt } from '@/lib/account-deletion/recovery'

type DeletionStatus = 'pending' | 'running' | 'waiting' | 'completed' | 'failed'

export default function DeleteAccountCard() {
  const { user } = useAuth()
  return user ? <AccountDeletion user={user} enabled={ACCOUNT_DELETION_AVAILABLE} /> : null
}

export function AccountDeletion({ user, enabled }: { user: User; enabled: boolean }) {
  const wallet = useWallet()
  const [confirming, setConfirming] = useState(false)
  const [confirmed, setConfirmed] = useState(false)
  const [password, setPassword] = useState('')
  const [busy, setBusy] = useState(false)
  const [status, setStatus] = useState<DeletionStatus | null>(null)
  const [error, setError] = useState('')
  const providers = user.providerData.map(provider => provider.providerId)
  const provider = providers.includes('password') ? 'password'
    : providers.includes('google.com') ? 'google.com'
    : providers.includes('apple.com') ? 'apple.com' : providers.length === 0 ? 'wallet' : null

  useEffect(() => {
    if (!enabled || !status || !['pending', 'running', 'waiting', 'failed'].includes(status)) return
    if (deletionCleanupCompleted(user.uid)) { setStatus('completed'); return }
    const abort = new AbortController()
    let timer: ReturnType<typeof setTimeout> | undefined
    const complete = (event: Event) => {
      if ((event as CustomEvent<{ uid: string }>).detail?.uid === user.uid) setStatus('completed')
    }
    window.addEventListener('argo-account-deletion-complete', complete)
    const poll = async () => {
      await recoverDeletionReceipts(abort.signal)
      if (!abort.signal.aborted) timer = setTimeout(() => void poll(), 10_000)
    }
    timer = setTimeout(() => void poll(), 10_000)
    return () => { abort.abort(); if (timer) clearTimeout(timer); window.removeEventListener('argo-account-deletion-complete', complete) }
  }, [enabled, status, user.uid])

  async function submit() {
    if (!enabled || !confirmed || busy || !provider) return
    setBusy(true); setError('')
    try {
      if (auth.currentUser?.uid !== user.uid) throw new Error('Account changed. Please try again.')
      let deletionProof: string | undefined
      if (provider === 'password') {
        if (!user.email || !password) throw new Error('Enter your password to continue.')
        await reauthenticateWithCredential(user, EmailAuthProvider.credential(user.email, password))
      } else if (provider === 'wallet') {
        if (!wallet.publicKey || !wallet.signMessage) throw new Error('Connect the linked wallet.')
        const address = wallet.publicKey.toBase58()
        const nonceResponse = await fetch('/api/auth/siws/nonce', { cache: 'no-store' })
        if (!nonceResponse.ok) throw new Error('Could not request a challenge.')
        const { nonce } = await nonceResponse.json() as { nonce: string }
        const message = buildSiwsMessage({ domain: window.location.hostname, address, statement: 'Confirm account deletion.', uri: window.location.origin, nonce, issuedAt: new Date().toISOString() })
        const signature = bs58.encode(await wallet.signMessage(new TextEncoder().encode(message)))
        if (auth.currentUser?.uid !== user.uid) throw new Error('Account changed.')
        const authToken = await user.getIdToken()
        if (auth.currentUser?.uid !== user.uid) throw new Error('Account changed.')
        const proofResponse = await fetch('/api/auth/siws/reauth', { method: 'POST', headers: { authorization: `Bearer ${authToken}`, 'content-type': 'application/json' }, body: JSON.stringify({ message, signature, address }), cache: 'no-store' })
        if (!proofResponse.ok) throw new Error('Could not verify wallet.')
        const proof = await proofResponse.json() as { deletionProof?: unknown }
        if (typeof proof.deletionProof !== 'string' || !proof.deletionProof) throw new Error('Invalid verification proof.')
        deletionProof = proof.deletionProof
      } else {
        await reauthenticateWithPopup(user, provider === 'google.com' ? googleProvider : appleProvider)
      }
      setPassword('')
      if (auth.currentUser?.uid !== user.uid) throw new Error('Account changed. Please try again.')
      const token = await user.getIdToken(true)
      if (auth.currentUser?.uid !== user.uid) throw new Error('Account changed. Please try again.')
      const response = await fetch('/api/account/deletion', { method: 'POST', headers: { authorization: `Bearer ${token}`, ...(deletionProof ? { 'content-type': 'application/json' } : {}) }, ...(deletionProof ? { body: JSON.stringify({ deletionProof }) } : {}), cache: 'no-store' })
      if (!response.ok) throw new Error('Could not start deletion.')
      const result = await response.json() as { status: DeletionStatus; receipt?: unknown }
      if (!['pending', 'running', 'waiting', 'completed', 'failed'].includes(result.status)) throw new Error('Could not confirm the request status.')
      // The receipt can be used after Firebase removes the login. Bind it to
      // the identity that was reauthenticated, even if another user signs in.
      saveDeletionReceipt(user.uid, result.receipt)
      setStatus(result.status === 'completed' ? 'waiting' : result.status)

    } catch {
      setError('Could not confirm the request. Deletion may have started; please contact support before retrying.')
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
        {provider === 'wallet' && (!wallet.publicKey || !wallet.signMessage) && <p className="text-sm">Connect your linked Solana wallet to verify deletion.</p>}
        {!provider && <p className="text-sm">This sign-in method cannot be verified here yet. Contact support for help.</p>}
        {error && <p role="alert" className="text-sm">{error}</p>}
        <button type="button" disabled={!confirmed || !provider || busy || (provider === 'password' && !password) || (provider === 'wallet' && (!wallet.publicKey || !wallet.signMessage))} onClick={() => void submit()} style={{ color: 'var(--danger)' }}>{busy ? 'Starting…' : 'Verify and delete account'}</button>
        <button type="button" disabled={busy} onClick={() => { setConfirming(false); setConfirmed(false); setPassword('') }}>Cancel</button>
      </>}
  </section>
}
