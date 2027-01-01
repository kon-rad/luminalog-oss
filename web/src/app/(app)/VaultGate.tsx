'use client'

import { Fragment, useEffect, useState, type ReactNode } from 'react'
import { useSession } from '@/lib/session/session-context'
import { auth } from '@/lib/firebase'
import { recheckJournalBackend, type BackendState } from '@/lib/data'
import MigrationScreen from './settings/vault-migration/MigrationScreen'

export default function VaultGate({ children }: { children: ReactNode }) {
  const { uid } = useSession()
  const [check, setCheck] = useState<{ uid: string; kind: BackendState['kind'] }>()
  const [retry, setRetry] = useState(0)
  useEffect(() => {
    if (!uid) return
    let active = true
    setCheck(undefined)
    void recheckJournalBackend().then(
      state => { if (active) setCheck({ uid, kind: state.kind }) },
      () => { if (active) setCheck({ uid, kind: 'unavailable' }) },
    )
    return () => { active = false }
  }, [uid, retry])
  if (!uid || check?.uid !== uid) return <p className="grid min-h-dvh place-items-center" role="status">Opening your journal…</p>
  if (check.kind === 'vault') return <Fragment key={uid}>{children}</Fragment>
  return <main className="mx-auto max-w-xl space-y-5 p-6">
    {check.kind === 'firestore'
      ? <MigrationScreen key={uid} />
      : <p role="alert">Your vault is unavailable. Check your connection and retry.</p>}
    <button type="button" onClick={() => setRetry(value => value + 1)}>Check vault again</button>
    <button type="button" className="ml-4" onClick={() => void auth.signOut()}>Sign out</button>
  </main>
}
