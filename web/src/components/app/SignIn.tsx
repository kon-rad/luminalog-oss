'use client'

// Sign-in gate screen: idle / loading / inline-error, one provider at a time.
// Both an OAuth popup being closed (Apple/Google) and the Solana wallet
// picker being dismissed without connecting are deliberate no-ops: the
// spinner clears and the user lands back on idle with no error banner,
// since neither is a real failure.

import { useState } from 'react'
import { signInWithEmailAndPassword } from 'firebase/auth'
import { auth } from '@/lib/firebase'
import Image from 'next/image'
import { FirebaseError } from 'firebase/app'
import { useAuth } from '@/lib/auth-context'
import { useSolanaSignIn } from '@/lib/wallet/useSolanaSignIn'

const IGNORED_ERROR_CODES = new Set(['auth/popup-closed-by-user', 'auth/cancelled-popup-request'])

type Provider = 'apple' | 'google' | 'solana' | 'email'

export default function SignIn() {
  const { signInWithApple, signInWithGoogle } = useAuth()
  const [loadingProvider, setLoadingProvider] = useState<Provider | null>(null)
  const [error, setError] = useState<string | null>(null)
  const startSolanaSignIn = useSolanaSignIn(
    (message) => {
      setError(message)
      setLoadingProvider(null)
    },
    () => setLoadingProvider(null),
  )

  const handle = async (provider: Provider) => {
    setError(null)
    setLoadingProvider(provider)
    try {
      if (provider === 'apple') {
        await signInWithApple()
      } else if (provider === 'google') {
        await signInWithGoogle()
      } else {
        startSolanaSignIn()
        return // loadingProvider clears via useSolanaSignIn's onError, or on navigation away on success
      }
    } catch (err) {
      const code = err instanceof FirebaseError ? err.code : undefined
      if (code && IGNORED_ERROR_CODES.has(code)) {
        // User closed the popup: not an error worth surfacing.
      } else {
        console.error('[SignIn] OAuth sign-in failed', err)
        setError('Sign-in failed. Please try again.')
      }
    } finally {
      if (provider !== 'solana') setLoadingProvider(null)
    }
  }

  const [emailOpen, setEmailOpen] = useState(false)
  const busy = loadingProvider !== null

  return (
    <div
      className="flex min-h-screen flex-col items-center justify-center gap-10 px-6"
      style={{ background: 'var(--bg)' }}
    >
      <div className="flex flex-col items-center gap-4 text-center">
        <Image unoptimized src="/logo.png" alt="Argo" width={56} height={56} />
        <p className="serif text-2xl font-semibold" style={{ color: 'var(--text)' }}>
          Argo
        </p>
        <p className="serif italic text-lg" style={{ color: 'var(--text2)' }}>
          Your journal, with a memory.
        </p>
      </div>

      <div className="flex w-full max-w-xs flex-col gap-3">
        {emailOpen ? (
          <form className="grid gap-3" onSubmit={async event => {
            event.preventDefault()
            if (busy) return
            const data = new FormData(event.currentTarget)
            setLoadingProvider('email')
            setError(null)
            try {
              await signInWithEmailAndPassword(auth, String(data.get('email')).trim(), String(data.get('password')))
            } catch {
              setError('Sign-in failed. Check your email and password and try again.')
            } finally {
              setLoadingProvider(null)
            }
          }}>
            <label>Email<input className="block w-full rounded-btn bg-transparent border p-3" type="email" name="email" autoComplete="username" required /></label>
            <label>Password<input className="block w-full rounded-btn bg-transparent border p-3" type="password" name="password" autoComplete="current-password" required /></label>
            <button type="submit" className="btn-amber-full" disabled={busy}>{loadingProvider === 'email' ? 'Signing in…' : 'Sign in'}</button>
          </form>
        ) : (
          <button className="btn-ghost justify-center" disabled={busy} onClick={() => setEmailOpen(true)}>Continue with email</button>
        )}
        <button
          type="button"
          onClick={() => handle('apple')}
          disabled={busy}
          className="btn-store w-full justify-center transition-opacity duration-150"
          style={{ opacity: busy && loadingProvider !== 'apple' ? 0.5 : 1 }}
        >
          {loadingProvider === 'apple' ? (
            <Spinner />
          ) : (
            <>
              <AppleGlyph />
              <span>Sign in with Apple</span>
            </>
          )}
        </button>

        <button
          type="button"
          onClick={() => handle('google')}
          disabled={busy}
          className="btn-ghost w-full justify-center transition-opacity duration-150"
          style={{ opacity: busy && loadingProvider !== 'google' ? 0.5 : 1 }}
        >
          {loadingProvider === 'google' ? (
            <Spinner />
          ) : (
            <>
              <GoogleGlyph />
              <span>Continue with Google</span>
            </>
          )}
        </button>

        <button
          type="button"
          onClick={() => handle('solana')}
          disabled={busy}
          className="btn-ghost w-full justify-center transition-opacity duration-150"
          style={{ opacity: busy && loadingProvider !== 'solana' ? 0.5 : 1 }}
        >
          {loadingProvider === 'solana' ? (
            <Spinner />
          ) : (
            <>
              <SolanaGlyph />
              <span>Connect Solana Wallet</span>
            </>
          )}
        </button>

        {error && (
          <p className="text-center text-sm" style={{ color: 'var(--danger)' }}>
            {error}
          </p>
        )}
      </div>
    </div>
  )
}

function Spinner() {
  return (
    <span
      className="inline-block h-4 w-4 animate-spin rounded-full border-2 border-white/40"
      style={{ borderTopColor: '#fff' }}
    />
  )
}

function AppleGlyph() {
  return (
    <svg width="18" height="18" viewBox="0 0 24 24" fill="#fff" aria-hidden="true">
      <path d="M16.365 1.43c0 1.14-.463 2.146-1.223 2.899-.83.822-2.014 1.457-3.033 1.376a3.51 3.51 0 0 1-.036-.463c0-1.096.535-2.19 1.244-2.914C14.13.79 15.55.024 16.33 0c.023.144.035.29.035.43zm4.14 16.13c-.484 1.116-.714 1.615-1.334 2.605-.866 1.383-2.088 3.107-3.605 3.122-1.348.014-1.694-.876-3.524-.867-1.829.01-2.209.881-3.558.867-1.517-.015-2.674-1.568-3.54-2.951-2.428-3.87-2.68-8.41-1.184-10.828 1.062-1.716 2.741-2.72 4.32-2.72 1.604 0 2.616.883 3.943.883 1.286 0 2.075-.884 3.933-.884 1.406 0 2.895.766 3.958 2.09-3.478 1.906-2.913 6.858.591 8.683z" />
    </svg>
  )
}

function GoogleGlyph() {
  return (
    <span
      className="flex h-[18px] w-[18px] items-center justify-center rounded-full text-[11px] font-bold"
      style={{ background: 'var(--accentSoft)', color: 'var(--accentDeep)' }}
      aria-hidden="true"
    >
      G
    </span>
  )
}

function SolanaGlyph() {
  return (
    <svg width="18" height="18" viewBox="0 0 24 24" aria-hidden="true">
      <defs>
        <linearGradient id="solana-glyph-gradient" x1="0" y1="0" x2="24" y2="24">
          <stop offset="0" stopColor="#9945FF" />
          <stop offset="1" stopColor="#14F195" />
        </linearGradient>
      </defs>
      <path
        fill="url(#solana-glyph-gradient)"
        d="M4.5 16.6c.2-.2.5-.3.8-.3h14.4c.5 0 .7.6.4.9l-3 3c-.2.2-.5.3-.8.3H1.9c-.5 0-.7-.6-.4-.9l3-3zm0-9.2c.2-.2.5-.3.8-.3h14.4c.5 0 .7.6.4.9l-3 3c-.2.2-.5.3-.8.3H1.9c-.5 0-.7-.6-.4-.9l3-3zM19.7 12c.2.2.3.5.3.8v0c0 .5-.6.7-.9.4l-3-3a1.1 1.1 0 0 1-.3-.8v0c0-.5.6-.7.9-.4l3 3z"
      />
    </svg>
  )
}
