'use client'
import { useEffect, useState } from 'react'
import { fetchCredits, type CreditsSummary } from './api'

/**
 * The allowance for the signed-in uid, or null while loading, when signed out,
 * or when the server could not answer. Callers render nothing for null.
 */
export function useCredits(uid: string | null): CreditsSummary | null {
  const [state, setState] = useState<{ uid: string; credits: CreditsSummary | null } | null>(null)
  useEffect(() => {
    if (!uid) return
    let cancelled = false
    void fetchCredits().then(credits => { if (!cancelled) setState({ uid, credits }) })
    return () => { cancelled = true }
  }, [uid])
  // Keyed by uid so one account's numbers are never shown to the next.
  return uid && state?.uid === uid ? state.credits : null
}
