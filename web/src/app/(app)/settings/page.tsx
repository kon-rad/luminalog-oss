'use client'

import JournalTransfer from '@/components/app/JournalTransfer'

import { useEffect, useState } from 'react'
import Link from 'next/link'
import { useRouter } from 'next/navigation'
import { ChevronRight, Sparkles, UserRound, Archive, LockKeyhole, SlidersHorizontal, ShieldAlert } from 'lucide-react'
import { useAuth } from '@/lib/auth-context'
import { useSession } from '@/lib/session/session-context'
import { AppearanceLink } from '@/components/app/Appearance'
import AISettingsCard from '@/components/app/AISettingsCard'
import SubscriptionCard from '@/components/app/SubscriptionCard'
import AllowanceCard from '@/components/app/AllowanceCard'
import DeleteAccountCard from '@/components/app/DeleteAccountCard'

export default function SettingsPage() {
  const { signOut } = useAuth()
  const { forgetThisBrowser } = useSession()
  const router = useRouter()
  const [signingOut, setSigningOut] = useState(false)
  const [confirmingForget, setConfirmingForget] = useState(false)

  // Signing out afterward is deliberate: clearing the slot while the DEK is
  // still cached in memory would leave a session that keeps working until the
  // next reload, which reads as the control having silently failed.
  const handleForgetBrowser = async () => {
    await forgetThisBrowser()
    setConfirmingForget(false)
    await signOut()
    router.push('/')
  }

  const handleSignOut = async () => {
    if (!window.confirm('Sign out of Argo?')) return
    setSigningOut(true)
    try {
      await signOut()
      router.push('/')
    } finally {
      setSigningOut(false)
    }
  }

  useEffect(() => {
    function revealTransfer() {
      if (location.hash !== '#transfer') return
      const panel = document.querySelector<HTMLDetailsElement>('#transfer-panel')
      if (panel) { panel.open = true; panel.scrollIntoView() }
    }
    revealTransfer()
    window.addEventListener('hashchange', revealTransfer)
    return () => window.removeEventListener('hashchange', revealTransfer)
  }, [])

  return (
    <div className="app-page settings-page">
      <h1 className="app-title">Settings</h1>
      <section>
        <h2 className="app-label">Your journal</h2>
        <div className="settings-group">
          <details id="transfer-panel">
            <summary className="settings-row">
              <Archive/><span>Journal transfer<span className="settings-detail">Export, verify or import a journal</span></span><ChevronRight/>
            </summary>
            <JournalTransfer/>
          </details>
          <AppearanceLink/>
          <Link href="/settings/about-me" className="settings-row"><UserRound/><span>About me</span><ChevronRight/></Link>
          <Link href="/dashboard" className="settings-row"><Sparkles/><span>Your Soul<span className="settings-detail">One star per 750-word day</span></span><ChevronRight/></Link>
        </div>
      </section>

      <section className="settings-stack">
        <h2 className="app-label">Plan and usage</h2>
      <SubscriptionCard />

      <AllowanceCard />

      </section>

      <section>
        <h2 className="app-label">Preferences and privacy</h2>
        <div className="settings-group">
          <details>
            <summary className="settings-row"><SlidersHorizontal/><span>AI settings</span><ChevronRight/></summary>
            <AISettingsCard />
          </details>
          <details>
            <summary className="settings-row"><LockKeyhole/><span>Encryption</span><ChevronRight/></summary>
            <div className="flex flex-col gap-2 p-4">
        <p className="text-sm" style={{ color: 'var(--text2)' }}>
          Your key is stored on this browser so you do not have to enter your recovery code every
          visit. Forgetting it removes the key from this device only. Your journal is untouched.
        </p>
        {confirmingForget ? (
          <div className="flex flex-col gap-2 pt-1">
            <p className="text-sm font-semibold" style={{ color: 'var(--text)' }}>
              You will need your recovery code to open Argo here again.
            </p>
            <button
              type="button"
              onClick={() => void handleForgetBrowser()}
              className="w-full rounded-btn py-2.5 text-sm font-semibold"
              style={{ color: 'var(--danger)', border: '1px solid var(--hairline2)' }}
            >
              Forget and sign out
            </button>
            <button
              type="button"
              onClick={() => setConfirmingForget(false)}
              className="w-full py-2 text-sm font-medium"
              style={{ color: 'var(--text2)' }}
            >
              Cancel
            </button>
          </div>
        ) : (
          <button
            type="button"
            onClick={() => setConfirmingForget(true)}
            className="self-start pt-1 text-sm font-semibold"
            style={{ color: 'var(--accent)' }}
          >
            Forget this browser
          </button>
        )}
            </div>
          </details>
          <details>
            <summary className="settings-row"><ShieldAlert/><span>Delete account</span><ChevronRight/></summary>
            <DeleteAccountCard />
          </details>
        </div>
      </section>

      <section className="card">
        <button
          type="button"
          onClick={handleSignOut}
          disabled={signingOut}
          className="min-h-11 w-full text-center text-sm font-semibold transition-opacity duration-150"
          style={{ color: 'var(--danger)', opacity: signingOut ? 0.6 : 1 }}
        >
          {signingOut ? 'Signing out…' : 'Sign Out'}
        </button>
      </section>
    </div>
  )
}
