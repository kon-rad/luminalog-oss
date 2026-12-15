'use client'

import { useState } from 'react'
import type { Counts, MigrationReport } from '../../../../../../packages/argo-vault-migrate/src/index.ts'
import type { PlainFailure } from './local'
import type { Stage } from './stages'

// What the migration screen looks like. It holds no migration logic: the page
// passes in what happened and what each button does, so every state can be
// rendered from plain values.
//
// Layout follows the Argo design system (Tighter Cards): flat cards with a
// 1 px line and an 8 px radius, 10 by 12 padding, 8 px between cards, one
// 44 px primary action, section labels in small caps.

export type Busy = null | 'dry-run' | 'migrate' | 'rollback'

export interface MigrationViewProps {
  /**
   * `vault`: already on its vault, nothing to migrate. `unavailable`: the
   * server refused to start a migration for this account.
   */
  account: 'firestore' | 'vault' | 'unavailable'
  /** False until the journal key is unlocked in this tab. */
  unlocked: boolean
  busy: Busy
  /** This browser holds a run that has not finished. */
  hasRun: boolean
  /** Null before anything ran in this tab and with no stored run. */
  stages: { mode: 'dry-run' | 'migrate'; rows: Stage[]; reads: number } | null
  fenceQuestion: { source: Counts; vault: Counts } | null
  failure: PlainFailure | null
  notice: string | null
  report: MigrationReport | null
  onMigrate: () => void
  onDryRun: () => void
  onStop: () => void
  onRollBack: () => void
  onAnswerFence: (go: boolean) => void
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
  switched: 'Done. This account now reads and writes its vault.',
  blocked: 'Blocked. The account is unchanged and still on Firestore.',
  failed: 'Failed. The account is still on Firestore.',
  cancelled: 'Stopped before older versions were affected. The account is unchanged. Migrate continues from here.',
  aborted: 'Stopped. Migrate continues from the last checkpoint.',
}

const ink = { color: 'var(--text)' }
const ink2 = { color: 'var(--text2)' }
const danger = { color: 'var(--danger)' }

// The 1 px line of the design system, set as a variable on the screen's root.
// The app's own hairline is too faint to outline a button.
const lineVar = '[--vm-line:#E2DACB] dark:[--vm-line:rgba(255,240,220,0.13)]'
const line = 'border-[color:var(--vm-line)]'
const card = `flex flex-col gap-2 rounded-[8px] border px-3 py-2.5 ${line}`
const cardStyle = { background: 'var(--surface)' }
const label = 'text-[11px] font-semibold uppercase tracking-[0.06em]'
const body = 'text-[13px] leading-[18px]'
// The darker accent of the design system: white text on it passes contrast.
const primary =
  'flex h-11 w-full items-center justify-center rounded-[8px] bg-[#B85A1A] text-[15px] font-semibold text-white disabled:opacity-50 dark:bg-[#E5A063] dark:text-[#16130E]'
const secondary = `flex h-11 w-full items-center justify-center rounded-[8px] text-[15px] font-semibold disabled:opacity-50`
const quiet = 'flex h-11 w-full items-center justify-center text-[13px] font-medium disabled:opacity-50'
// Inline, because the global button reset removes a border set by a class.
const buttonLine = '1px solid var(--vm-line)'
const outline = { color: 'var(--text)', border: buttonLine }

function formatBytes(bytes: number): string {
  if (bytes < 1024) return `${bytes} B`
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KiB`
  return `${(bytes / (1024 * 1024)).toFixed(1)} MiB`
}

export default function MigrationView(props: MigrationViewProps) {
  const { account, unlocked, busy, hasRun, stages, fenceQuestion, failure, notice, report } = props
  const [confirmingRollback, setConfirmingRollback] = useState(false)
  const running = busy === 'dry-run' || busy === 'migrate'

  return (
    <div className={`flex flex-col gap-2 ${lineVar}`}>
      <h1 className="serif pb-1 text-[26px] font-semibold leading-[30px]" style={ink}>
        Vault migration
      </h1>

      {!unlocked ? (
        <section className={card} style={cardStyle}>
          <p className={body} style={ink2}>
            Unlock your journal with your recovery code first, then open this page again.
          </p>
        </section>
      ) : account === 'unavailable' ? (
        <section className={card} style={cardStyle} role="alert">
          <h2 className={label} style={ink2}>
            Status
          </h2>
          <p className={`${body} font-semibold`} style={ink}>
            Migration is not available for this account. Nothing was changed.
          </p>
        </section>
      ) : account === 'vault' ? (
        <section className={card} style={cardStyle}>
          <h2 className={label} style={ink2}>
            Status
          </h2>
          <p className={`${body} font-semibold`} style={ink}>
            This account is on its vault. There is nothing to migrate.
          </p>
        </section>
      ) : (
        <section className={card} style={cardStyle}>
          <h2 className={label} style={ink2}>
            Move this journal to its vault
          </h2>
          <p className={body} style={ink2}>
            Copies this account's journal from Firestore into its vault, checks the copy, then switches the account.
            Firestore is only read. Keep this tab open while it runs. You are asked once, after the copy is verified,
            before older app versions stop saving.
          </p>
          <p className={body} style={ink2}>
            Persona conversations and memories, graph suggestions and decisions, and the info archive stay on Firebase
            and keep working there. They are not copied and do not stop the switch.
          </p>
          {hasRun && !running ? (
            <p className={`${body} font-semibold`} style={ink}>
              A migration started in this browser is not finished. Continue picks it up from its last checkpoint.
            </p>
          ) : null}
          <button type="button" className={primary} disabled={busy !== null} onClick={props.onMigrate}>
            {busy === 'migrate' ? 'Migrating' : hasRun ? 'Continue migration' : 'Migrate'}
          </button>
          <button type="button" className={secondary} style={outline} disabled={busy !== null} onClick={props.onDryRun}>
            {busy === 'dry-run' ? 'Dry run in progress' : 'Dry run (reads only, writes nothing)'}
          </button>
          {running ? (
            <button type="button" className={quiet} style={ink2} onClick={props.onStop}>
              Stop at the next step
            </button>
          ) : null}
        </section>
      )}

      {unlocked && stages ? (
        <section className={card} style={cardStyle} aria-live="polite">
          <h2 className={label} style={ink2}>
            {stages.mode === 'migrate' ? 'Progress' : 'Dry run progress'}
          </h2>
          <ol className="flex flex-col gap-1.5">
            {stages.rows.map((stage, index) => (
              <StageRow key={stage.id} stage={stage} index={index} />
            ))}
          </ol>
          {stages.reads > 0 ? (
            <p className="text-[11px] tabular-nums" style={ink2}>
              {stages.reads.toLocaleString('en-US')} Firestore reads so far
            </p>
          ) : null}
        </section>
      ) : null}

      {unlocked && fenceQuestion ? (
        <section className={card} style={cardStyle} role="alertdialog" aria-labelledby="fence-title">
          <h2 id="fence-title" className={label} style={danger}>
            Confirm the switch
          </h2>
          <p className={`${body} font-semibold`} style={ink}>
            The copy is complete and verified. If you continue, older app versions stop saving for this account. Only
            versions that use the vault can save after this. The account is then switched to its vault.
          </p>
          <CountsTable source={fenceQuestion.source} vault={fenceQuestion.vault} />
          <button type="button" className={primary} onClick={() => props.onAnswerFence(true)}>
            Stop older versions from saving and switch
          </button>
          <button type="button" className={quiet} style={ink2} onClick={() => props.onAnswerFence(false)}>
            Not now. Leave the account as it is
          </button>
        </section>
      ) : null}

      {unlocked && failure ? (
        <section className={card} style={cardStyle} role="alert">
          <h2 className={label} style={danger}>
            What went wrong
          </h2>
          <p className={`${body} font-semibold`} style={ink}>
            {failure.reason}
          </p>
          {failure.detail ? (
            <p className="break-words text-[11px] leading-[15px]" style={ink2}>
              Technical detail: {failure.detail}
            </p>
          ) : null}
        </section>
      ) : null}

      {unlocked && notice ? (
        <section className={card} style={cardStyle}>
          <p className={body} style={ink}>
            {notice}
          </p>
        </section>
      ) : null}

      {unlocked && report ? <ReportView report={report} /> : null}

      {unlocked && hasRun && !running ? (
        <section className={card} style={cardStyle}>
          <h2 className={label} style={ink2}>
            Roll back
          </h2>
          <p className={body} style={ink2}>
            Returns this account to Firestore so older app versions can save again. It is refused once the account has
            saved to its vault.
          </p>
          {confirmingRollback ? (
            <>
              <button
                type="button"
                className={secondary}
                style={{ ...danger, border: buttonLine }}
                onClick={() => {
                  setConfirmingRollback(false)
                  props.onRollBack()
                }}
              >
                Roll back to Firestore
              </button>
              <button type="button" className={quiet} style={ink2} onClick={() => setConfirmingRollback(false)}>
                Cancel
              </button>
            </>
          ) : (
            <button
              type="button"
              className={secondary}
              style={{ ...danger, border: buttonLine }}
              disabled={busy !== null}
              onClick={() => setConfirmingRollback(true)}
            >
              {busy === 'rollback' ? 'Rolling back' : 'Roll back'}
            </button>
          )}
        </section>
      ) : null}
    </div>
  )
}

const STATE_WORD: Record<Stage['state'], string> = {
  pending: 'not started',
  active: 'in progress',
  done: 'done',
  paused: 'paused here',
  failed: 'stopped here',
}

function StageRow({ stage, index }: { stage: Stage; index: number }) {
  const done = stage.state === 'done'
  const failed = stage.state === 'failed'
  const current = stage.state === 'active' || stage.state === 'paused'
  const marker = failed
    ? { background: 'var(--danger)', color: '#fff', borderColor: 'var(--danger)' }
    : done
      ? { background: 'var(--text)', color: 'var(--surface)', borderColor: 'var(--text)' }
      : current
        ? { background: 'transparent', color: 'var(--text)', borderColor: 'var(--text)' }
        : { background: 'transparent', color: 'var(--text3)', borderColor: 'var(--text3)' }
  return (
    <li className="flex items-start gap-2" data-state={stage.state}>
      <span
        aria-hidden
        className={`mt-px flex h-[18px] w-[18px] shrink-0 items-center justify-center rounded-full border text-[10px] font-semibold tabular-nums ${stage.state === 'active' ? 'animate-pulse' : ''}`}
        style={marker}
      >
        {done ? '✓' : failed ? '!' : index + 1}
      </span>
      <span className="flex min-w-0 flex-1 flex-col">
        <span
          className={`${body} ${current || failed ? 'font-semibold' : ''}`}
          style={stage.state === 'pending' ? ink2 : failed ? danger : ink}
        >
          {stage.label}
          <span className="font-normal" style={ink2}>
            {stage.state === 'pending' ? '' : ` (${STATE_WORD[stage.state]})`}
          </span>
        </span>
        {stage.detail ? (
          <span className="text-[12px] leading-[16px] tabular-nums" style={ink2}>
            {stage.detail}
          </span>
        ) : null}
      </span>
    </li>
  )
}

function CountsTable({ source, vault }: { source: Counts; vault: Counts | null }) {
  return (
    <table className="w-full text-[13px]" style={ink}>
      <thead>
        <tr style={ink2}>
          <th className="py-0.5 text-left font-medium">Type</th>
          <th className="py-0.5 text-right font-medium">Firestore</th>
          <th className="py-0.5 text-right font-medium">Vault</th>
        </tr>
      </thead>
      <tbody>
        {COUNT_LABELS.map(([key, text]) => (
          <tr key={key} style={vault && vault[key] !== source[key] ? danger : undefined}>
            <td className="py-0.5">{text}</td>
            <td className="py-0.5 text-right tabular-nums">{source[key].toLocaleString('en-US')}</td>
            <td className="py-0.5 text-right tabular-nums">{vault ? vault[key].toLocaleString('en-US') : ''}</td>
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
  const left = report.unmapped.filter((item) => item.leftOnFirebase)
  const leftShown = left.filter((item) => item.count === null || item.count > 0)
  const leftEmpty = left.length - leftShown.length
  const other = report.unmapped.filter((item) => !item.leftOnFirebase && (item.count === null || item.count > 0))
  const reads = report.firestoreReads
  const bad = report.outcome === 'failed' || report.outcome === 'blocked'
  const sub = `${body} font-semibold`
  const list = `list-disc pl-5 ${body}`

  return (
    <section className={card} style={cardStyle}>
      <h2 className={label} style={ink2}>
        {report.mode === 'dry-run' ? 'Dry run report' : 'Report'}
      </h2>
      <p className={sub} style={bad ? danger : ink}>
        {OUTCOME_TEXT[report.outcome]}
      </p>

      {report.blockers.length > 0 ? (
        <div className="flex flex-col gap-1">
          <h3 className={sub} style={ink}>
            What blocks the switch ({report.blockers.length})
          </h3>
          <ul className={list} style={ink}>
            {report.blockers.slice(0, 50).map((blocker, index) => (
              <li key={index}>{blocker.message}</li>
            ))}
          </ul>
        </div>
      ) : null}

      <CountsTable source={report.source} vault={report.vault} />

      <dl className={`grid grid-cols-[auto_1fr] gap-x-3 gap-y-0.5 ${body}`} style={ink}>
        <dt style={ink2}>Firestore reads, this run</dt>
        <dd className="tabular-nums">
          {reads.thisRun.toLocaleString('en-US')} (counts {reads.probes}, copy {reads.copy}, after the switch point{' '}
          {reads.delta})
        </dd>
        {reads.cumulative !== reads.thisRun ? (
          <>
            <dt style={ink2}>Reads including earlier attempts</dt>
            <dd className="tabular-nums">{reads.cumulative.toLocaleString('en-US')}</dd>
          </>
        ) : null}
        {report.mode === 'dry-run' ? (
          <>
            <dt style={ink2}>Reads a full migration will use</dt>
            <dd className="tabular-nums">about {reads.estimatedRemaining.toLocaleString('en-US')}</dd>
          </>
        ) : null}
        <dt style={ink2}>Media files</dt>
        <dd className="tabular-nums">
          {report.media.refs} referenced in place, {report.media.checked} checked, {report.media.missing.length} missing,{' '}
          {formatBytes(report.media.bytes)}
        </dd>
        <dt style={ink2}>Vault records</dt>
        <dd className="tabular-nums">
          about {formatBytes(report.estimatedBytes.vaultObjects)} to write ({formatBytes(report.estimatedBytes.recordsPlaintext)}{' '}
          before encoding)
        </dd>
        {report.vaultRevision > 0 ? (
          <>
            <dt style={ink2}>Vault revision</dt>
            <dd className="tabular-nums">{report.vaultRevision}</dd>
          </>
        ) : null}
        {report.delta.journalsIndexAvailable === false ? (
          <>
            <dt style={ink2}>Index</dt>
            <dd>journals(userId, updatedAt) is missing, so entries are read a second time during the switch.</dd>
          </>
        ) : null}
      </dl>

      {left.length > 0 ? (
        <div className="flex flex-col gap-1">
          <h3 className={sub} style={ink}>
            Left on Firebase, not migrated
          </h3>
          <ul className={list} style={ink}>
            {leftShown.map((item) => (
              <li key={item.id}>
                {item.label}: {item.count === null ? 'cannot be counted from this page' : `${item.count} documents`}
              </li>
            ))}
            {leftEmpty > 0 ? (
              <li>
                {leftEmpty} other {leftEmpty === 1 ? 'collection is' : 'collections are'} empty
              </li>
            ) : null}
          </ul>
        </div>
      ) : null}

      {other.length > 0 ? (
        <div className="flex flex-col gap-1">
          <h3 className={sub} style={ink}>
            Replaced by the vault catalog
          </h3>
          <ul className={list} style={ink}>
            {other.map((item) => (
              <li key={item.id}>
                {item.label}: {item.count === null ? 'not countable' : `${item.count} documents`}
                {item.blocksSwitch ? ' (blocks the switch)' : ''}
              </li>
            ))}
          </ul>
        </div>
      ) : null}

      {report.quarantine.length > 0 ? (
        <div className="flex flex-col gap-1">
          <h3 className={sub} style={ink}>
            Documents that could not be read ({report.quarantine.length})
          </h3>
          <ul className={`${list} break-all`} style={ink}>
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
          <h3 className={sub} style={ink}>
            Media keys the vault would refuse ({report.refusedMedia.length})
          </h3>
          <ul className={`${list} break-all`} style={ink}>
            {report.refusedMedia.slice(0, 100).map((item) => (
              <li key={`${item.path}/${item.id}/${item.key}`}>
                {item.path}/{item.id}: {item.key} ({item.reason})
              </li>
            ))}
          </ul>
        </div>
      ) : null}

      {report.media.missing.length > 0 ? (
        <div className="flex flex-col gap-1">
          <h3 className={sub} style={ink}>
            Media files that are missing in storage ({report.media.missing.length})
          </h3>
          <ul className={`${list} break-all`} style={ink}>
            {report.media.missing.slice(0, 100).map((ref) => (
              <li key={ref}>{ref}</li>
            ))}
          </ul>
        </div>
      ) : null}

      {report.pendingRecordings.length > 0 ? (
        <p className={body} style={ink}>
          Call recordings still uploading in: {report.pendingRecordings.join(', ')}
        </p>
      ) : null}

      {report.steps.length > 0 ? (
        <details>
          <summary className={`${body} cursor-pointer`} style={ink2}>
            Step log ({report.steps.length})
          </summary>
          <ol className={`list-decimal pl-5 ${body}`} style={ink2}>
            {report.steps.map((step, index) => (
              <li key={index}>{step}</li>
            ))}
          </ol>
        </details>
      ) : null}

      <button type="button" className={secondary} style={outline} onClick={download}>
        Download the full report (JSON)
      </button>
    </section>
  )
}
