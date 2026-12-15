'use client'

import { useCallback, useEffect, useRef, useState } from 'react'
import { useAuth } from '@/lib/auth-context'
import { loadSlot } from '@/lib/crypto/keys/browserSlot'
import MigrationView from './MigrationView'
import {
  getRun, MAX_RESUMES, migrationShown, plainRefusal, POLL_MS, postRun, RunRefused, stageIndex, stageRows, toBase64,
  type RunView,
} from './run'

// A thin trigger. The migration runs in the API: this screen sends one request
// to start it, asks for progress every two seconds and sends the request again
// when the server lost the run (a restart). It shows nothing unless the server
// says this account may migrate. It reads neither Firestore nor storage.

type Access = 'checking' | 'hidden' | 'shown' | 'vault'

export default function MigrationScreen({ pollMs = POLL_MS }: { pollMs?: number }) {
  const { user } = useAuth()
  const [access, setAccess] = useState<Access>('checking')
  const [view, setView] = useState<RunView | null>(null)
  const [reached, setReached] = useState(0)
  const [sending, setSending] = useState<null | 'migrate' | 'dry-run'>(null)
  const [failure, setFailure] = useState<string | null>(null)
  const resumes = useRef(0)

  const show = useCallback((next: RunView) => {
    setView(next)
    setReached((held) => (next.state === 'running' ? Math.max(held, stageIndex(next.stage)) : held))
    if (next.state === 'done' && !next.dryRun) setAccess('vault')
  }, [])

  const refused = useCallback((error: unknown) => {
    if (error instanceof RunRefused && error.code === 'migration_not_allowed') return setAccess('hidden')
    if (error instanceof RunRefused && error.code === 'already_on_vault') return setAccess('vault')
    setFailure(plainRefusal(error))
  }, [])

  // Shown only when the API says this account is allowed. A run that is
  // already working, or was interrupted, is picked up where it stands.
  useEffect(() => {
    let current = true
    setAccess('checking')
    setView(null)
    if (!user) return
    const getToken = (force: boolean) => user.getIdToken(force)
    void (async () => {
      if (!(await migrationShown(getToken))) {
        if (current) setAccess('hidden')
        return
      }
      let run: RunView | null = null
      try {
        run = await getRun(getToken)
      } catch {
        // The buttons still work; the first press reports what is wrong.
      }
      if (!current) return
      setAccess('shown')
      if (run) show(run)
    })()
    return () => {
      current = false
    }
  }, [user, show])

  const send = useCallback(
    async (dryRun: boolean) => {
      if (!user) return
      setSending(dryRun ? 'dry-run' : 'migrate')
      setFailure(null)
      try {
        // The key this browser holds for the account, sent once in the request body.
        const bytes = await loadSlot(user.uid)
        if (!bytes) {
          setFailure('This browser does not hold the journal key. Unlock your journal here with your recovery code, then open this page again.')
          return
        }
        const dataKey = toBase64(bytes)
        bytes.fill(0)
        const getToken = (force: boolean) => user.getIdToken(force)
        const started = await postRun(getToken, dataKey, dryRun)
        setReached(0)
        show({ runId: started.runId, state: started.state, stage: 'starting', done: 0, total: 0, error: null, dryRun })
      } catch (error) {
        refused(error)
      } finally {
        setSending(null)
      }
    },
    [user, show, refused],
  )

  // While a run works: ask again after the interval. A run the server lost is sent again.
  const state = view?.state
  const dryRun = view?.dryRun === true
  useEffect(() => {
    if (!user || access !== 'shown' || sending) return
    if (state !== 'running' && state !== 'interrupted') return
    let current = true
    const timer = setTimeout(async () => {
      if (state === 'interrupted') {
        if (dryRun || resumes.current >= MAX_RESUMES) return
        resumes.current++
        await send(false)
        return
      }
      try {
        const next = await getRun((force) => user.getIdToken(force))
        if (current) show({ ...next })
      } catch (error) {
        // One missed answer is not a failure: ask again at the next interval.
        if (current && error instanceof RunRefused && error.status !== 502) refused(error)
        else if (current) setView((held) => (held ? { ...held } : held))
      }
    }, pollMs)
    return () => {
      current = false
      clearTimeout(timer)
    }
  }, [user, access, sending, state, dryRun, view, pollMs, send, show, refused])

  // Not allowed, or not known yet: the same empty page either way.
  if (access === 'checking' || access === 'hidden') {
    return (
      <p className="text-sm" style={{ color: 'var(--text2)' }}>
        {access === 'checking' ? '' : 'Page not found.'}
      </p>
    )
  }

  const working = sending !== null || state === 'running' || (state === 'interrupted' && !dryRun && resumes.current < MAX_RESUMES)
  return (
    <MigrationView
      account={access === 'vault' ? 'vault' : 'firestore'}
      working={working}
      sending={sending}
      view={view}
      rows={view && view.state !== 'idle' ? stageRows(view, reached) : null}
      failure={failure ?? (view?.state === 'failed' ? view.error ?? 'The run failed. The account was not switched.' : null)}
      onMigrate={() => {
        resumes.current = 0
        void send(false)
      }}
      onDryRun={() => void send(true)}
    />
  )
}
