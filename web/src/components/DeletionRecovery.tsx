'use client'
import { useEffect } from 'react'
import { useAuth } from '@/lib/auth-context'
import { recoverDeletionReceipts } from '@/lib/account-deletion/recovery'

/** Runs at the root so receipt cleanup survives logout and page reload. */
export default function DeletionRecovery() {
  const { user, loading } = useAuth()
  useEffect(() => {
    if (loading) return
    const abort = new AbortController()
    let timer: ReturnType<typeof setTimeout> | undefined
    async function run() {
      await recoverDeletionReceipts(abort.signal)
      if (!abort.signal.aborted) timer = setTimeout(() => void run(), 10_000)
    }
    void run()
    return () => { abort.abort(); if (timer) clearTimeout(timer) }
  }, [user?.uid, loading])
  return null
}
