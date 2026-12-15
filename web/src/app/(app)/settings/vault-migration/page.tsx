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
  type ProgressEvent,
} from '../../../../../../packages/argo-vault-migrate/src/index.ts'
import { deviceId, ensureRunId, forgetRun, loadRunId, localCheckpointStore, probeAllowed } from './local'

// Hidden screen: reached by URL only, never linked. It shows nothing unless the
// server says this account may migrate. The migration runs in this tab because
// only an unlocked client holds the key. It reads Firestore and never writes or
// deletes there.

const FIRESTORE_SDK = {
  collection, doc, query, where, orderBy, startAfter, limit, documentId, Timestamp,
  getDoc: getDocFromServer,
  getDocs: getDocsFromServer,
  getCountFromServer,
}

const COUNT_LABELS: [keyof Counts, string][] = [
  ['entry', 'Entries'],
  ['conversation', 'Conversations'],
  ['message', 'Messages'],
  ['report', 'Reports'],
  ['memory', 'Memories'],
  ['state', 'State'],
  ['profile', 'Profile'],
  ['preferences', 'Preferences'],
]

const OUTCOME_TEXT: Record<MigrationReport['outcome'], string> = {
  'dry-run': 'Dry run finished. Nothing was written.',
  switched: 'Switched. This account now reads and writes its vault.',
  blocked: 'Blocked. The account is unchanged and still on Firestore.',
  failed: 'Failed. The account is still on Firestore.',
  cancelled: 'Stopped before the fence. The account is unchanged. Migrate continues from here.',
  aborted: 'Stopped. Migrate continues from the last checkpoint.',
}

type Access = 'checking' | 'denied' | 'allowed'
type Busy = null | 'dry-run' | 'migrate' | 'rollback'

const heading = 'text-sm font-semibold uppercase tracking-wide'
const muted = { color: 'var(--text2)' }

function formatBytes(bytes: number): string {
  if (bytes < 1024) return `${bytes} B`
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KiB`
  return `${(bytes / (1024 * 1024)).toFixed(1)} MiB`
}

export default function VaultMigrationPage() {
  const { user } = useAuth()
  const uid = user?.uid ?? null
  const [access, setAccess] = useState<Access>('checking')
  const [busy, setBusy] = useState<Busy>(null)
  const [progress, setProgress] = useState<ProgressEvent | null>(null)
  const [report, setReport] = useState<MigrationReport | null>(null)
  const [message, setMessage] = useState<string | null>(null)
  const [confirmingStart, setConfirmingStart] = useState(false)
  const [confirmingRollback, setConfirmingRollback] = useState(false)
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

  useEffect(() => {
    let current = true
    setAccess('checking')
    if (!api || !uid) return
    setHasRun(loadRunId(window.localStorage, uid) !== null)
    void probeAllowed(api).then((allowed) => {
      if (current) setAccess(allowed ? 'allowed' : 'denied')
    })
    return () => {
      current = false
    }
  }, [api, uid])

  // Leaving the page stops the run at its next step. It can be continued.
  useEffect(() => () => stop.current?.abort(), [])

  const run = useCallback(
    async (mode: 'dry-run' | 'migrate') => {
      const dek = getCachedDEK()
      if (!user || !api || !dek) return
      setBusy(mode)
      setMessage(null)
      setReport(null)
      setProgress(null)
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
          onProgress: (event) => setProgress(event),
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
          setAccess('denied')
        } else if (err instanceof MigrationRunFinished) {
          forgetRun(window.localStorage, user.uid)
          setHasRun(false)
          setMessage(`The earlier run is ${err.runState}. Press Migrate again to start a new run.`)
        } else {
          setMessage(err instanceof Error ? err.message : String(err))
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
    setMessage(null)
    setConfirmingRollback(false)
    try {
      const status = await api.migration({ action: 'rollback', runId })
      forgetRun(window.localStorage, user.uid)
      setHasRun(false)
      setReport(null)
      setMessage(`Rolled back. The account is on ${status.backend === 'firestore' ? 'Firestore' : status.backend} and older app versions can save again.`)
    } catch (err) {
      if (err instanceof MigrationApiError && err.code === 'reconcile_required') {
        setMessage('Roll back refused: this account has already saved to its vault. Going back now would lose those changes, so it needs a manual reconcile.')
      } else if (err instanceof MigrationApiError && err.status === 403) {
        setAccess('denied')
      } else {
        setMessage(err instanceof Error ? err.message : String(err))
      }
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
  if (access !== 'allowed') {
    return (
      <p className="text-sm" style={muted}>
        {access === 'checking' ? '' : 'Page not found.'}
      </p>
    )
  }

  if (!getCachedDEK()) {
    return (
      <section className="card flex flex-col gap-2 p-4">
        <h1 className="serif text-2xl font-semibold" style={{ color: 'var(--text)' }}>
          Vault migration
        </h1>
        <p className="text-sm" style={muted}>
          Unlock your journal with your recovery code first, then open this page again.
        </p>
      </section>
    )
  }

  const button = 'w-full rounded-btn py-2.5 text-sm font-semibold disabled:opacity-50'
  const outline = { color: 'var(--text)', border: '1px solid var(--hairline2)' }

  return (
    <div className="flex flex-col gap-5">
      <h1 className="serif text-2xl font-semibold" style={{ color: 'var(--text)' }}>
        Vault migration
      </h1>

      <section className="card flex flex-col gap-3 p-4">
        <h2 className={heading} style={muted}>
          Run
        </h2>
        <p className="text-sm" style={muted}>
          Copies this account's journal from Firestore into its vault, checks the copy, then switches the account.
          Firestore is only read. Keep this tab open while it runs. A stopped run continues from its last checkpoint.
        </p>
        <p className="text-sm" style={muted}>
          Persona conversations and persona memories are not part of the vault yet. They stay on Firebase and are not
          migrated. They do not stop a switch.
        </p>

        <button type="button" className={button} style={outline} disabled={busy !== null} onClick={() => void run('dry-run')}>
          {busy === 'dry-run' ? 'Dry run in progress' : 'Dry run'}
        </button>

        {confirmingStart ? (
          <div className="flex flex-col gap-2">
            <p className="text-sm font-semibold" style={{ color: 'var(--text)' }}>
              This copies the journal into the vault. You are asked once more before older app versions are stopped
              from saving and the account is switched.
            </p>
            <button
              type="button"
              className={button}
              style={{ background: 'var(--accent)', color: '#fff' }}
              onClick={() => {
                setConfirmingStart(false)
                void run('migrate')
              }}
            >
              Start the copy
            </button>
            <button type="button" className="w-full py-2 text-sm font-medium" style={muted} onClick={() => setConfirmingStart(false)}>
              Cancel
            </button>
          </div>
        ) : (
          <button type="button" className={button} style={outline} disabled={busy !== null} onClick={() => setConfirmingStart(true)}>
            {busy === 'migrate' ? 'Migration in progress' : hasRun ? 'Migrate (continue)' : 'Migrate'}
          </button>
        )}

        {busy === 'dry-run' || busy === 'migrate' ? (
          <button type="button" className="w-full py-2 text-sm font-medium" style={muted} onClick={() => stop.current?.abort()}>
            Stop at the next step
          </button>
        ) : null}

        {confirmingRollback ? (
          <div className="flex flex-col gap-2">
            <p className="text-sm font-semibold" style={{ color: 'var(--text)' }}>
              Roll back returns this account to Firestore. It is refused once the account has saved to its vault.
            </p>
            <button type="button" className={button} style={{ color: 'var(--danger)', border: '1px solid var(--hairline2)' }} onClick={() => void rollBack()}>
              Roll back to Firestore
            </button>
            <button type="button" className="w-full py-2 text-sm font-medium" style={muted} onClick={() => setConfirmingRollback(false)}>
              Cancel
            </button>
          </div>
        ) : (
          <button
            type="button"
            className={button}
            style={{ color: 'var(--danger)', border: '1px solid var(--hairline2)' }}
            disabled={busy !== null || !hasRun}
            onClick={() => setConfirmingRollback(true)}
          >
            {busy === 'rollback' ? 'Rolling back' : 'Roll back'}
          </button>
        )}
        {!hasRun ? (
          <p className="text-xs" style={muted}>
            Roll back needs the run this browser started. There is none stored here.
          </p>
        ) : null}
      </section>

      {fenceQuestion ? (
        <section className="card flex flex-col gap-3 p-4" role="alertdialog" aria-labelledby="fence-title">
          <h2 id="fence-title" className={heading} style={{ color: 'var(--danger)' }}>
            Confirm the switch
          </h2>
          <p className="text-sm font-semibold" style={{ color: 'var(--text)' }}>
            The copy is complete and verified. If you continue, old app versions will stop saving for this account.
            Only versions that use the vault can save after this. The account is then switched to its vault.
          </p>
          <CountsTable source={fenceQuestion.source} vault={fenceQuestion.vault} />
          <button
            type="button"
            className={button}
            style={{ background: 'var(--accent)', color: '#fff' }}
            onClick={() => answerFence(true)}
          >
            Stop old versions from saving and switch
          </button>
          <button type="button" className="w-full py-2 text-sm font-medium" style={muted} onClick={() => answerFence(false)}>
            Not now. Leave the account as it is
          </button>
        </section>
      ) : null}

      {busy && progress ? (
        <section className="card flex flex-col gap-2 p-4" aria-live="polite">
          <h2 className={heading} style={muted}>
            Progress
          </h2>
          <p className="text-sm" style={{ color: 'var(--text)' }}>
            {progress.phase}
            {progress.collection ? `: ${progress.collection}` : ''} ({progress.step})
          </p>
          <p className="text-sm" style={muted}>
            {progress.source.entry} entries, {progress.source.conversation} conversations, {progress.source.message} messages
            read. {progress.reads} Firestore reads.
            {progress.revision ? ` Vault revision ${progress.revision}.` : ''}
          </p>
        </section>
      ) : null}

      {message ? (
        <section className="card p-4">
          <p className="text-sm" style={{ color: 'var(--text)' }}>
            {message}
          </p>
        </section>
      ) : null}

      {report ? <ReportView report={report} /> : null}
    </div>
  )
}

function CountsTable({ source, vault }: { source: Counts; vault: Counts | null }) {
  return (
    <table className="w-full text-sm" style={{ color: 'var(--text)' }}>
      <thead>
        <tr style={muted}>
          <th className="py-1 text-left font-medium">Type</th>
          <th className="py-1 text-right font-medium">Firestore</th>
          <th className="py-1 text-right font-medium">Vault</th>
        </tr>
      </thead>
      <tbody>
        {COUNT_LABELS.map(([key, label]) => (
          <tr key={key} style={vault && vault[key] !== source[key] ? { color: 'var(--danger)' } : undefined}>
            <td className="py-0.5">{label}</td>
            <td className="py-0.5 text-right tabular-nums">{source[key]}</td>
            <td className="py-0.5 text-right tabular-nums">{vault ? vault[key] : ''}</td>
          </tr>
        ))}
      </tbody>
    </table>
  )
}

function ReportView({ report }: { report: MigrationReport }) {
  const download = () => {
    const blob = new Blob([JSON.stringify(report, null, 2)], { type: 'application/json' })
    const url = URL.createObjectURL(blob)
    const link = document.createElement('a')
    link.href = url
    link.download = `vault-migration-${report.mode}-${new Date(report.finishedAtMs).toISOString().slice(0, 19).replace(/:/g, '')}.json`
    link.click()
    URL.revokeObjectURL(url)
  }
  const unmapped = report.unmapped.filter((item) => !item.leftOnFirebase && (item.count === null || item.count > 0))
  const leftOnFirebase = report.unmapped.filter((item) => item.leftOnFirebase)
  const reads = report.firestoreReads

  return (
    <section className="card flex flex-col gap-4 p-4">
      <h2 className={heading} style={muted}>
        Report
      </h2>
      <p className="text-sm font-semibold" style={{ color: report.outcome === 'failed' || report.outcome === 'blocked' ? 'var(--danger)' : 'var(--text)' }}>
        {OUTCOME_TEXT[report.outcome]}
      </p>
      {report.error ? (
        <p className="text-sm" style={{ color: 'var(--danger)' }}>
          {report.error}
        </p>
      ) : null}

      {report.blockers.length > 0 ? (
        <div className="flex flex-col gap-1">
          <h3 className="text-sm font-semibold" style={{ color: 'var(--text)' }}>
            What blocks the switch ({report.blockers.length})
          </h3>
          <ul className="list-disc pl-5 text-sm" style={{ color: 'var(--text)' }}>
            {report.blockers.slice(0, 50).map((blocker, index) => (
              <li key={index}>{blocker.message}</li>
            ))}
          </ul>
        </div>
      ) : null}

      <CountsTable source={report.source} vault={report.vault} />

      <dl className="grid grid-cols-[auto_1fr] gap-x-4 gap-y-1 text-sm" style={{ color: 'var(--text)' }}>
        <dt style={muted}>Firestore reads, this run</dt>
        <dd className="tabular-nums">
          {reads.thisRun} (counts {reads.probes}, copy {reads.copy}, after the fence {reads.delta})
        </dd>
        {reads.cumulative !== reads.thisRun ? (
          <>
            <dt style={muted}>Reads including earlier attempts</dt>
            <dd className="tabular-nums">{reads.cumulative}</dd>
          </>
        ) : null}
        {report.mode === 'dry-run' ? (
          <>
            <dt style={muted}>Reads a full migration will use</dt>
            <dd className="tabular-nums">about {reads.estimatedRemaining}</dd>
          </>
        ) : null}
        <dt style={muted}>Media objects</dt>
        <dd className="tabular-nums">
          {report.media.refs} referenced in place, {report.media.checked} checked, {report.media.missing.length} missing,{' '}
          {formatBytes(report.media.bytes)}
        </dd>
        <dt style={muted}>Vault records</dt>
        <dd className="tabular-nums">
          about {formatBytes(report.estimatedBytes.vaultObjects)} to write ({formatBytes(report.estimatedBytes.recordsPlaintext)} before encoding)
        </dd>
        {report.vaultRevision > 0 ? (
          <>
            <dt style={muted}>Vault revision</dt>
            <dd className="tabular-nums">{report.vaultRevision}</dd>
          </>
        ) : null}
        {report.delta.journalsIndexAvailable === false ? (
          <>
            <dt style={muted}>Index</dt>
            <dd>journals(userId, updatedAt) is missing, so entries are read a second time after the fence.</dd>
          </>
        ) : null}
      </dl>

      {unmapped.length > 0 ? (
        <div className="flex flex-col gap-1">
          <h3 className="text-sm font-semibold" style={{ color: 'var(--text)' }}>
            Collections with no vault mapping
          </h3>
          <ul className="list-disc pl-5 text-sm" style={{ color: 'var(--text)' }}>
            {unmapped.map((item) => (
              <li key={item.id}>
                {item.blocker} {item.label}: {item.count === null ? 'not countable' : `${item.count} documents`}
                {item.blocksSwitch ? '' : ' (does not block)'}
              </li>
            ))}
          </ul>
        </div>
      ) : null}

      {leftOnFirebase.length > 0 ? (
        <div className="flex flex-col gap-1">
          <h3 className="text-sm font-semibold" style={{ color: 'var(--text)' }}>
            Left on Firebase, not migrated
          </h3>
          <ul className="list-disc pl-5 text-sm" style={{ color: 'var(--text)' }}>
            {leftOnFirebase.map((item) => (
              <li key={item.id}>
                {item.label}: {item.count === null ? 'cannot be counted from this page' : `${item.count} documents`}
              </li>
            ))}
          </ul>
        </div>
      ) : null}

      {report.quarantine.length > 0 ? (
        <div className="flex flex-col gap-1">
          <h3 className="text-sm font-semibold" style={{ color: 'var(--text)' }}>
            Quarantined documents ({report.quarantine.length})
          </h3>
          <ul className="list-disc pl-5 text-sm break-all" style={{ color: 'var(--text)' }}>
            {report.quarantine.slice(0, 100).map((item) => (
              <li key={`${item.path}/${item.id}`}>
                {item.path}/{item.id}: {item.reason}
              </li>
            ))}
          </ul>
        </div>
      ) : null}

      {report.refusedMedia.length > 0 ? (
        <div className="flex flex-col gap-1">
          <h3 className="text-sm font-semibold" style={{ color: 'var(--text)' }}>
            Media keys the vault would refuse ({report.refusedMedia.length})
          </h3>
          <ul className="list-disc pl-5 text-sm break-all" style={{ color: 'var(--text)' }}>
            {report.refusedMedia.slice(0, 100).map((item) => (
              <li key={`${item.path}/${item.id}/${item.key}`}>
                {item.path}/{item.id}: {item.key} ({item.reason})
              </li>
            ))}
          </ul>
        </div>
      ) : null}

      {report.pendingRecordings.length > 0 ? (
        <p className="text-sm" style={{ color: 'var(--text)' }}>
          Call recordings still uploading in: {report.pendingRecordings.join(', ')}
        </p>
      ) : null}

      {report.steps.length > 0 ? (
        <ol className="list-decimal pl-5 text-sm" style={muted}>
          {report.steps.map((step, index) => (
            <li key={index}>{step}</li>
          ))}
        </ol>
      ) : null}

      <button type="button" className="w-full rounded-btn py-2.5 text-sm font-semibold" style={{ color: 'var(--text)', border: '1px solid var(--hairline2)' }} onClick={download}>
        Download the full report (JSON)
      </button>
    </section>
  )
}
