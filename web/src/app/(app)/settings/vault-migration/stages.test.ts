import { describe, expect, it } from 'vitest'
import type {
  Counts,
  MigrationCheckpoint,
  MigrationReport,
  ProgressEvent,
} from '../../../../../../packages/argo-vault-migrate/src/index.ts'
import { applyEvent, completedBy, countsLine, endOf, resumedProgress, stageRows, startProgress } from './stages'

const counts = (entry: number, extra: Partial<Counts> = {}): Counts => ({
  entry, conversation: 2, message: 30, report: 4, memory: 5, state: 1, profile: 1, preferences: 1, ...extra,
})
const event = (phase: ProgressEvent['phase'], step: string, extra: Partial<ProgressEvent> = {}): ProgressEvent => ({
  phase, step, reads: 10, source: counts(3), ...extra,
})
const states = (rows: { state: string }[]) => rows.map((r) => r.state)

// The events of a full migration, in the order the migrator emits them.
const FULL: ProgressEvent[] = [
  event('start', 'started'),
  event('probe', 'unmapped-counted'),
  event('copy', 'checkpoint', { collection: 'journals', revision: 1 }),
  event('copy', 'checkpoint', { collection: 'chats', revision: 2 }),
  event('copy', 'checkpoint', { revision: 3 }),
  event('verify', 'verified', { revision: 3 }),
  event('fence', 'fenced'),
  event('delta', 'delta-committed', { revision: 4 }),
  event('verify', 'verified-after-fence'),
  event('counts', 'counts-recorded'),
  event('switch', 'switched'),
]

describe('migration stages', () => {
  it('advances one stage at a time through a full migration', () => {
    expect(FULL.map((e) => completedBy('migrate', e))).toEqual([0, 1, 1, 1, 2, 3, 4, 5, 5, 6, 7])
  })

  it('shows the stage in progress, its counts and the collection being copied', () => {
    let progress = startProgress('migrate')
    expect(states(stageRows(progress, 'running'))).toEqual(['active', 'pending', 'pending', 'pending', 'pending', 'pending', 'pending'])
    for (const e of FULL.slice(0, 4)) progress = applyEvent(progress, e)
    const rows = stageRows(progress, 'running')
    expect(states(rows)).toEqual(['done', 'active', 'pending', 'pending', 'pending', 'pending', 'pending'])
    expect(rows[1].detail).toBe('3 entries, 2 conversations, 30 messages, 4 reports, 5 memories copied. Now: conversations. Vault revision 2.')
    expect(progress.reads).toBe(10)
  })

  it('marks the fence stage as waiting while the confirmation is open', () => {
    let progress = startProgress('migrate')
    for (const e of FULL.slice(0, 6)) progress = applyEvent(progress, e)
    const rows = stageRows(progress, 'running', { awaitingConfirmation: true, vault: counts(3) })
    expect(states(rows)).toEqual(['done', 'done', 'done', 'active', 'pending', 'pending', 'pending'])
    expect(rows[3].detail).toBe('Waiting for your confirmation below.')
    expect(rows[2].detail).toBe('In the vault: 3 entries, 2 conversations, 30 messages, 4 reports, 5 memories.')
  })

  it('ends with every stage done after a switch, and stops at the failed stage otherwise', () => {
    let progress = startProgress('migrate')
    for (const e of FULL) progress = applyEvent(progress, e)
    const switched = { outcome: 'switched' } as MigrationReport
    expect(states(stageRows(progress, endOf(switched, false)))).toEqual(Array(7).fill('done'))

    let failing = startProgress('migrate')
    for (const e of FULL.slice(0, 3)) failing = applyEvent(failing, e)
    const failed = { outcome: 'failed' } as MigrationReport
    expect(states(stageRows(failing, endOf(failed, false)))).toEqual(['done', 'failed', 'pending', 'pending', 'pending', 'pending', 'pending'])
    const aborted = { outcome: 'aborted' } as MigrationReport
    expect(states(stageRows(failing, endOf(aborted, false)))[1]).toBe('paused')
    expect(endOf(null, true)).toBe('running')
    expect(endOf({ outcome: 'blocked' } as MigrationReport, false)).toBe('failed')
    expect(endOf({ outcome: 'cancelled' } as MigrationReport, false)).toBe('paused')
  })

  it('never moves backwards when a continued run skips the stages it finished', () => {
    // After a reload: the copy is done, the server says fenced.
    const checkpoint = { v: 1, phase: 'copied', revision: 9, reads: 400, source: counts(120) } as unknown as MigrationCheckpoint
    let progress = resumedProgress(checkpoint, 'fenced')
    expect(progress).toMatchObject({ mode: 'migrate', completed: 4, reads: 400, revision: 9 })
    expect(states(stageRows(progress, 'paused'))).toEqual(['done', 'done', 'done', 'done', 'paused', 'pending', 'pending'])
    // The continued run starts over with `start` and `probe`: the list stays where it was.
    progress = applyEvent(progress, event('start', 'started', { source: counts(120) }))
    progress = applyEvent(progress, event('probe', 'unmapped-counted', { source: counts(120) }))
    expect(progress.completed).toBe(4)
    progress = applyEvent(progress, event('delta', 'delta-committed', { source: counts(121) }))
    expect(progress.completed).toBe(5)
    expect(stageRows(progress, 'running')[1].detail).toContain('121 entries')
  })

  it('restores an unfinished copy after a reload from the stored checkpoint', () => {
    const checkpoint = { v: 1, phase: 'copy', revision: 2, reads: 55, source: counts(40) } as unknown as MigrationCheckpoint
    const rows = stageRows(resumedProgress(checkpoint, 'copying'), 'paused')
    expect(states(rows)).toEqual(['done', 'paused', 'pending', 'pending', 'pending', 'pending', 'pending'])
    expect(rows[1].detail).toBe('40 entries, 2 conversations, 30 messages, 4 reports, 5 memories copied. Vault revision 2.')
    // No checkpoint in this browser: the run starts from the first stage.
    expect(states(stageRows(resumedProgress(null, 'copying'), 'paused'))[0]).toBe('paused')
  })

  it('has three stages for a dry run', () => {
    let progress = startProgress('dry-run')
    progress = applyEvent(progress, event('probe', 'unmapped-counted'))
    progress = applyEvent(progress, event('copy', 'collection-read', { collection: 'journals' }))
    const rows = stageRows(progress, 'running')
    expect(rows.map((r) => r.id)).toEqual(['check', 'copy', 'media'])
    expect(states(rows)).toEqual(['done', 'active', 'pending'])
    expect(rows[1].detail).toBe('3 entries, 2 conversations, 30 messages, 4 reports, 5 memories read. Now: entries.')
    const done = { outcome: 'dry-run' } as MigrationReport
    expect(states(stageRows(progress, endOf(done, false)))).toEqual(['done', 'done', 'done'])
  })

  it('words single and large counts', () => {
    expect(countsLine(counts(1, { conversation: 1, message: 3210, report: 1, memory: 1 }))).toBe(
      '1 entry, 1 conversation, 3,210 messages, 1 report, 1 memory',
    )
  })
})
