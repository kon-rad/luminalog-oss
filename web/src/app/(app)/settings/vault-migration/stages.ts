// The stages of a run as the screen shows them, worked out from the migrator's
// progress events. No journal text passes through here: only counts and names.

import type {
  Counts,
  MigrationCheckpoint,
  MigrationReport,
  ProgressEvent,
} from '../../../../../../packages/argo-vault-migrate/src/index.ts'

export type RunMode = 'dry-run' | 'migrate'
export type StageState = 'pending' | 'active' | 'done' | 'paused' | 'failed'

export interface Stage {
  id: string
  label: string
  state: StageState
  /** Counts and facts for this stage, already worded. */
  detail: string | null
}

const MIGRATE_STAGES: [string, string][] = [
  ['check', 'Check the account'],
  ['copy', 'Copy the journal into the vault'],
  ['verify', 'Verify the copy'],
  ['fence', 'Stop older app versions from saving'],
  ['delta', 'Copy what changed meanwhile'],
  ['reverify', 'Verify again and record the counts'],
  ['switch', 'Switch the account to its vault'],
]

const DRY_RUN_STAGES: [string, string][] = [
  ['check', 'Check the account'],
  ['copy', 'Read and map every document'],
  ['media', 'Check that media files exist'],
]

export function stageNames(mode: RunMode): [string, string][] {
  return mode === 'migrate' ? MIGRATE_STAGES : DRY_RUN_STAGES
}

/** How many stages are complete once this event has been seen. */
export function completedBy(mode: RunMode, event: ProgressEvent): number {
  if (mode === 'dry-run') {
    if (event.phase === 'start') return 0
    if (event.phase === 'probe' || event.phase === 'copy') return 1
    return 3
  }
  switch (event.phase) {
    case 'start':
      return 0
    case 'probe':
      return 1
    case 'copy':
      // The checkpoint without a collection is the one that closes the copy.
      return event.step === 'checkpoint' && !event.collection ? 2 : 1
    case 'verify':
      return event.step === 'verified-after-fence' ? 5 : 3
    case 'fence':
      return 4
    case 'delta':
      return 5
    case 'counts':
      return 6
    case 'switch':
      return 7
  }
}

/** What the screen remembers of a run between events. */
export interface RunProgress {
  mode: RunMode
  /** Stages complete so far. Never goes down: a continued run skips events of finished stages. */
  completed: number
  source: Counts | null
  reads: number
  revision: number | null
  collection: string | null
}

export function startProgress(mode: RunMode, completed = 0, source: Counts | null = null): RunProgress {
  return { mode, completed, source, reads: 0, revision: null, collection: null }
}

export function applyEvent(progress: RunProgress, event: ProgressEvent): RunProgress {
  return {
    mode: progress.mode,
    completed: Math.max(progress.completed, completedBy(progress.mode, event)),
    source: event.source,
    reads: event.reads,
    revision: event.revision ?? progress.revision,
    collection: event.phase === 'copy' ? (event.collection ?? null) : null,
  }
}

/**
 * Where an unfinished run stands, from what this browser stored and what the
 * server says, so the stage list can be shown again after a reload.
 */
export function resumedProgress(checkpoint: MigrationCheckpoint | null, migrationState: string): RunProgress {
  let completed = 0
  if (checkpoint) completed = checkpoint.phase === 'copied' ? 2 : 1
  if (migrationState === 'verifying') completed = Math.max(completed, 3)
  if (migrationState === 'fenced') completed = Math.max(completed, 4)
  return {
    mode: 'migrate',
    completed,
    source: checkpoint ? checkpoint.source : null,
    reads: checkpoint ? checkpoint.reads : 0,
    revision: checkpoint ? checkpoint.revision : null,
    collection: null,
  }
}

const COLLECTION_LABELS: Record<string, string> = {
  user: 'profile',
  journals: 'entries',
  chats: 'conversations',
  dailyReports: 'daily reports',
  encouragements: 'encouragements',
  mirrorInputs: 'mirror inputs',
  facts: 'memories',
  factState: 'memory state',
}

const number = (n: number): string => n.toLocaleString('en-US')

/** `412 entries, 48 conversations, 3,210 messages, 30 reports, 85 memories`. */
export function countsLine(counts: Counts): string {
  return [
    `${number(counts.entry)} ${counts.entry === 1 ? 'entry' : 'entries'}`,
    `${number(counts.conversation)} ${counts.conversation === 1 ? 'conversation' : 'conversations'}`,
    `${number(counts.message)} ${counts.message === 1 ? 'message' : 'messages'}`,
    `${number(counts.report)} ${counts.report === 1 ? 'report' : 'reports'}`,
    `${number(counts.memory)} ${counts.memory === 1 ? 'memory' : 'memories'}`,
  ].join(', ')
}

export type RunEnd = 'running' | 'paused' | 'failed' | 'finished'

/** How a finished report leaves the stage list. */
export function endOf(report: MigrationReport | null, busy: boolean): RunEnd {
  if (busy) return 'running'
  if (!report) return 'paused'
  if (report.outcome === 'switched' || report.outcome === 'dry-run') return 'finished'
  if (report.outcome === 'failed' || report.outcome === 'blocked') return 'failed'
  return 'paused'
}

/** The rows of the stage list. */
export function stageRows(
  progress: RunProgress,
  end: RunEnd,
  extra: { vault?: Counts | null; awaitingConfirmation?: boolean } = {},
): Stage[] {
  const vault = extra.vault ?? null
  const names = stageNames(progress.mode)
  const completed = end === 'finished' ? names.length : Math.min(progress.completed, names.length)
  return names.map(([id, label], index) => {
    let state: StageState = 'pending'
    if (index < completed) state = 'done'
    else if (index === completed) state = end === 'running' ? 'active' : end === 'failed' ? 'failed' : 'paused'

    let detail: string | null = null
    if (id === 'copy' && progress.source && state !== 'pending') {
      const read = progress.mode === 'migrate' ? 'copied' : 'read'
      detail = `${countsLine(progress.source)} ${read}.`
      if (state === 'active' && progress.collection) {
        detail += ` Now: ${COLLECTION_LABELS[progress.collection] ?? progress.collection}.`
      }
      if (progress.mode === 'migrate' && progress.revision) detail += ` Vault revision ${number(progress.revision)}.`
    }
    if (id === 'verify' && state === 'done' && vault) detail = `In the vault: ${countsLine(vault)}.`
    if (id === 'fence' && state === 'active' && extra.awaitingConfirmation) detail = 'Waiting for your confirmation below.'
    if (id === 'fence' && state === 'done') detail = 'Only app versions that use the vault can save now.'
    if (id === 'reverify' && state === 'done' && vault) detail = `Firestore and vault match: ${countsLine(vault)}.`
    return { id, label, state, detail }
  })
}
