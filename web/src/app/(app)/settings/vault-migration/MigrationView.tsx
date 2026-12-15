'use client'

import type { RunView, StageRow as Row } from './run'

// What the migration screen looks like. It holds no logic: the screen passes in
// what the server reported and what each button does, so every state can be
// rendered from plain values.
//
// Layout follows the Argo design system (Tighter Cards): flat cards with a
// 1 px line and an 8 px radius, 10 by 12 padding, 8 px between cards, one
// 44 px primary action, section labels in small caps.

export interface MigrationViewProps {
  /** `vault`: the account is on its vault, there is nothing to migrate. */
  account: 'firestore' | 'vault'
  /** A request is in flight or the server is working on a run. */
  working: boolean
  sending: null | 'migrate' | 'dry-run'
  /** The run as the server last reported it, or null before the first answer. */
  view: RunView | null
  /** Null when there is no run to show. */
  rows: Row[] | null
  /** A plain sentence, or null. */
  failure: string | null
  onMigrate: () => void
  onDryRun: () => void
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
// Inline, because the global button reset removes a border set by a class.
const outline = { color: 'var(--text)', border: '1px solid var(--vm-line)' }

export default function MigrationView(props: MigrationViewProps) {
  const { account, working, sending, view, rows, failure } = props
  const dryRun = view?.dryRun === true
  const migrating = sending === 'migrate' || (working && view !== null && !dryRun && sending === null)
  const dryRunning = sending === 'dry-run' || (working && dryRun && sending === null)

  return (
    <div className={`flex flex-col gap-2 ${lineVar}`}>
      <h1 className="serif pb-1 text-[26px] font-semibold leading-[30px]" style={ink}>
        Vault migration
      </h1>

      {account === 'vault' ? (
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
            The server copies this account's journal from Firestore into its vault, checks the copy, stops older app
            versions from saving, copies what changed meanwhile and switches the account. Firestore is only read. You
            can close this page: the run continues on the server.
          </p>
          <p className={body} style={ink2}>
            Persona conversations and memories, graph suggestions and decisions, and the info archive stay on Firebase
            and keep working there. They are not copied and do not stop the switch.
          </p>
          <button type="button" className={primary} disabled={working} onClick={props.onMigrate}>
            {migrating ? 'Migrating' : 'Migrate'}
          </button>
          <button type="button" className={secondary} style={outline} disabled={working} onClick={props.onDryRun}>
            {dryRunning ? 'Dry run in progress' : 'Dry run (reads only, writes nothing)'}
          </button>
        </section>
      )}

      {rows ? (
        <section className={card} style={cardStyle} aria-live="polite">
          <h2 className={label} style={ink2}>
            {dryRun ? 'Dry run progress' : 'Progress'}
          </h2>
          <ol className="flex flex-col gap-1.5">
            {rows.map((row, index) => (
              <StageRow key={row.id} row={row} index={index} />
            ))}
          </ol>
          {view?.state === 'interrupted' ? (
            <p className={body} style={ink2}>
              The server stopped in the middle of the run. It continues from its last checkpoint.
            </p>
          ) : null}
          {view?.state === 'done' && dryRun ? (
            <p className={`${body} font-semibold`} style={ink}>
              Dry run finished. Nothing was written, and nothing would stop a migration.
            </p>
          ) : null}
        </section>
      ) : null}

      {failure ? (
        <section className={card} style={cardStyle} role="alert">
          <h2 className={label} style={danger}>
            What went wrong
          </h2>
          <p className={`${body} font-semibold`} style={ink}>
            {failure}
          </p>
        </section>
      ) : null}
    </div>
  )
}

const STATE_WORD: Record<Row['state'], string> = {
  pending: 'not started',
  active: 'in progress',
  done: 'done',
  paused: 'paused here',
  failed: 'stopped here',
}

function StageRow({ row, index }: { row: Row; index: number }) {
  const done = row.state === 'done'
  const failed = row.state === 'failed'
  const current = row.state === 'active' || row.state === 'paused'
  const marker = failed
    ? { background: 'var(--danger)', color: '#fff', borderColor: 'var(--danger)' }
    : done
      ? { background: 'var(--text)', color: 'var(--surface)', borderColor: 'var(--text)' }
      : current
        ? { background: 'transparent', color: 'var(--text)', borderColor: 'var(--text)' }
        : { background: 'transparent', color: 'var(--text3)', borderColor: 'var(--text3)' }
  return (
    <li className="flex items-start gap-2" data-state={row.state} data-stage={row.id}>
      <span
        aria-hidden
        className={`mt-px flex h-[18px] w-[18px] shrink-0 items-center justify-center rounded-full border text-[10px] font-semibold tabular-nums ${row.state === 'active' ? 'animate-pulse' : ''}`}
        style={marker}
      >
        {done ? '✓' : failed ? '!' : index + 1}
      </span>
      <span className="flex min-w-0 flex-1 flex-col">
        <span
          className={`${body} ${current || failed ? 'font-semibold' : ''}`}
          style={row.state === 'pending' ? ink2 : failed ? danger : ink}
        >
          {row.label}
          <span className="font-normal" style={ink2}>
            {row.state === 'pending' ? '' : ` (${STATE_WORD[row.state]})`}
          </span>
        </span>
        {row.detail ? (
          <span className="text-[12px] leading-[16px] tabular-nums" style={ink2}>
            {row.detail}
          </span>
        ) : null}
      </span>
    </li>
  )
}
