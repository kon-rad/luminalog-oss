'use client'

import { useCallback, useEffect, useMemo, useRef, useState } from 'react'
import {
  collection,
  doc,
  documentId,
  getCountFromServer,
  getDocFromServer,
  getDocsFromServer,
  limit,
  orderBy,
  query,
  startAfter,
  Timestamp,
  where,
} from 'firebase/firestore'
import { useAuth } from '@/lib/auth-context'
import { db } from '@/lib/firebase'
import { getCachedDEK } from '@/lib/crypto/dek'
import { createSessionVaultStore } from '@/lib/vault/storage/sessionStore'
import { CLIENT_FORMAT_VERSION } from '@/lib/vault/sync/catalogClient'
import {
  createFirebaseReader,
  createHttpMigrationApi,
  createMigrator,
  MigrationApiError,
  MigrationNotAllowed,
  MigrationRunFinished,
  type Counts,
  type MigrationApi,
  type MigrationReport,
} from '../../../../../../packages/argo-vault-migrate/src/index.ts'
import {
  checkAvailability,
  deviceId,
  ensureRunId,
  fetchAccount,
  forgetRun,
  loadRunId,
  localCheckpointStore,
  plainFailure,
  type PlainFailure,
} from './local'
import MigrationView, { type Busy } from './MigrationView'
import { applyEvent, endOf, resumedProgress, stageRows, startProgress, type RunProgress } from './stages'

// Hidden screen: reached by URL only, never linked. It shows nothing unless the
// server says this account is allowed to migrate. The migration runs in this
// tab because only an unlocked client holds the key. It reads Firestore and
// never writes or deletes there. What it looks like is in MigrationView.

const FIRESTORE_SDK = {
  collection, doc, query, where, orderBy, startAfter, limit, documentId, Timestamp,
  getDoc: getDocFromServer,
  getDocs: getDocsFromServer,
  getCountFromServer,
}

type Access = 'checking' | 'hidden' | 'firestore' | 'vault' | 'unavailable'

export default function VaultMigrationPage() {
  const { user } = useAuth()
  const uid = user?.uid ?? null
  const [access, setAccess] = useState<Access>('checking')
  const [busy, setBusy] = useState<Busy>(null)
  const [progress, setProgress] = useState<RunProgress | null>(null)
  const [report, setReport] = useState<MigrationReport | null>(null)
  const [failure, setFailure] = useState<PlainFailure | null>(null)
  const [notice, setNotice] = useState<string | null>(null)
  const [fenceQuestion, setFenceQuestion] = useState<{ source: Counts; vault: Counts } | null>(null)
  const [hasRun, setHasRun] = useState(false)
  const fenceAnswer = useRef<((go: boolean) => void) | null>(null)
  const stop = useRef<AbortController | null>(null)

  const api: MigrationApi | null = useMemo(() => {
    if (!user) return null
    return createHttpMigrationApi({
      getToken: (forceRefresh) => user.getIdToken(forceRefresh),
      deviceId: deviceId(window.localStorage),
    })
  }, [user])

  // Shown only when the API says this account is allowed. After a reload, a
  // run this browser started is shown again where it stopped.
  useEffect(() => {
    let current = true
    setAccess('checking')
    if (!api || !user) return
    const held = loadRunId(window.localStorage, user.uid) !== null
    setHasRun(held)
    void (async () => {
      const availability = await checkAvailability(() => fetchAccount((force) => user.getIdToken(force)), api, held)
      if (!current) return
      if (availability.state === 'hidden') return setAccess('hidden')
      if (availability.state === 'switched') return setAccess('vault')
      if (held) {
        const checkpoint = await localCheckpointStore(window.localStorage).load(user.uid)
        if (!current) return
        setProgress(resumedProgress(checkpoint, availability.migrationState))
      }
      setAccess('firestore')
    })()
    return () => {
      current = false
    }
  }, [api, user])

  // Leaving the page stops the run at its next step. It can be continued.
  useEffect(() => () => stop.current?.abort(), [])

  const run = useCallback(
    async (mode: 'dry-run' | 'migrate') => {
      const dek = getCachedDEK()
      if (!user || !api || !dek) return
      setBusy(mode)
      setFailure(null)
      setNotice(null)
      setReport(null)
      // A continued run keeps the stages it already finished.
      setProgress((held) => (mode === 'migrate' && held?.mode === 'migrate' ? held : startProgress(mode)))
      const controller = new AbortController()
      stop.current = controller
      // A dry run calls neither the API nor a write URL, so it needs no stored run.
      const runId = mode === 'migrate' ? ensureRunId(window.localStorage, user.uid) : crypto.randomUUID()
      if (mode === 'migrate') setHasRun(true)
      // The same object URL route as the sync engine. The run ID in the body is
      // what lets a write through once old writers are fenced.
      const store = createSessionVaultStore({ formatVersion: CLIENT_FORMAT_VERSION, migrationRunId: runId })
      try {
        const migrator = createMigrator({
          uid: user.uid,
          reader: createFirebaseReader(db, FIRESTORE_SDK),
          store,
          api,
          dek,
          now: () => Date.now(),
          runId,
          deviceId: deviceId(window.localStorage),
          checkpoints: localCheckpointStore(window.localStorage),
          signal: controller.signal,
          onProgress: (event) => setProgress((held) => applyEvent(held ?? startProgress(mode), event)),
          options: {
            confirmFence: (summary) =>
              new Promise<boolean>((resolve) => {
                fenceAnswer.current = resolve
                setFenceQuestion({ source: summary.source, vault: summary.vault })
              }),
          },
        })
        const result = mode === 'dry-run' ? await migrator.dryRun() : await migrator.migrate()
        setReport(result)
        if (result.outcome === 'failed' && result.error) setFailure(plainFailure(result.error))
        if (result.outcome === 'switched') setAccess('vault')
        // A failed or blocked run is finished on the server. The next attempt is a new run.
        if (mode === 'migrate' && (result.outcome === 'failed' || result.outcome === 'blocked')) {
          const rollbackPending = result.steps.some((step) => step.startsWith('ROLLBACK DID NOT COMPLETE'))
          if (!rollbackPending) {
            forgetRun(window.localStorage, user.uid)
            setHasRun(false)
          }
        }
      } catch (err) {
        if (err instanceof MigrationNotAllowed) {
          // The server refused `start` (403 migration_not_allowed). Nothing happened.
          forgetRun(window.localStorage, user.uid)
          setHasRun(false)
          setProgress(null)
          setAccess('unavailable')
        } else if (err instanceof MigrationRunFinished) {
          forgetRun(window.localStorage, user.uid)
          setHasRun(false)
          setProgress(null)
          setNotice(`The earlier run is ${err.runState === 'rolled_back' ? 'rolled back' : err.runState}. Press Migrate to start a new run.`)
        } else {
          setFailure(plainFailure(err))
        }
      } finally {
        store.dispose()
        stop.current = null
        fenceAnswer.current = null
        setFenceQuestion(null)
        setBusy(null)
      }
    },
    [api, user],
  )

  const rollBack = useCallback(async () => {
    if (!user || !api) return
    const runId = loadRunId(window.localStorage, user.uid)
    if (!runId) return
    setBusy('rollback')
    setFailure(null)
    setNotice(null)
    try {
      const status = await api.migration({ action: 'rollback', runId })
      forgetRun(window.localStorage, user.uid)
      setHasRun(false)
      setReport(null)
      setProgress(null)
      setAccess(status.backend === 'vault' ? 'vault' : 'firestore')
      setNotice('Rolled back. The account is on Firestore and older app versions can save again.')
    } catch (err) {
      if (err instanceof MigrationApiError && err.status === 403) setAccess('unavailable')
      else setFailure(plainFailure(err))
    } finally {
      setBusy(null)
    }
  }, [api, user])

  const answerFence = (go: boolean) => {
    fenceAnswer.current?.(go)
    fenceAnswer.current = null
    setFenceQuestion(null)
  }

  // Not allowed, or not known yet: the same empty page either way.
  if (access === 'checking' || access === 'hidden') {
    return (
      <p className="text-sm" style={{ color: 'var(--text2)' }}>
        {access === 'checking' ? '' : 'Page not found.'}
      </p>
    )
  }

  const stages = progress
    ? {
        mode: progress.mode,
        reads: progress.reads,
        rows: stageRows(progress, endOf(report, busy === 'dry-run' || busy === 'migrate'), {
          vault: report?.vault ?? fenceQuestion?.vault ?? null,
          awaitingConfirmation: fenceQuestion !== null,
        }),
      }
    : null

  return (
    <MigrationView
      account={access}
      unlocked={getCachedDEK() !== null}
      busy={busy}
      hasRun={hasRun}
      stages={stages}
      fenceQuestion={fenceQuestion}
      failure={failure}
      notice={notice}
      report={report}
      onMigrate={() => void run('migrate')}
      onDryRun={() => void run('dry-run')}
      onStop={() => stop.current?.abort()}
      onRollBack={() => void rollBack()}
      onAnswerFence={answerFence}
    />
  )
}
