// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react'
import type { Counts, MigrationReport } from '../../../../../../packages/argo-vault-migrate/src/index.ts'
import MigrationView, { type MigrationViewProps } from './MigrationView'
import { applyEvent, stageRows, startProgress } from './stages'

afterEach(cleanup)

const counts: Counts = { entry: 412, conversation: 48, message: 3210, report: 30, memory: 85, state: 1, profile: 1, preferences: 1 }

function props(extra: Partial<MigrationViewProps> = {}): MigrationViewProps {
  return {
    account: 'firestore',
    unlocked: true,
    busy: null,
    hasRun: false,
    stages: null,
    fenceQuestion: null,
    failure: null,
    notice: null,
    report: null,
    onMigrate: vi.fn(),
    onDryRun: vi.fn(),
    onStop: vi.fn(),
    onRollBack: vi.fn(),
    onAnswerFence: vi.fn(),
    ...extra,
  }
}

function report(extra: Partial<MigrationReport> = {}): MigrationReport {
  return {
    mode: 'migrate', outcome: 'switched', uid: 'u', runId: 'r', vaultId: 'v', startedAtMs: 1, finishedAtMs: 2,
    source: counts, vault: counts, vaultRevision: 12, mapping: [], quarantine: [], refusedMedia: [], pendingRecordings: [],
    unmapped: [
      { id: 'personaChats', blocker: 'B1', label: 'Persona conversations', count: 4, blocksSwitch: false, leftOnFirebase: true },
      { id: 'personaMemories', blocker: 'B2', label: 'Persona memories', count: null, blocksSwitch: false, leftOnFirebase: true },
      { id: 'graphCandidates', blocker: 'B3', label: 'Graph candidates', count: 0, blocksSwitch: false, leftOnFirebase: true },
      { id: 'infoArchive', blocker: 'B4', label: 'Info archive', count: 0, blocksSwitch: false, leftOnFirebase: true },
      { id: 'graphSourceRegistry', blocker: 'B6', label: 'Graph source registry', count: 7, blocksSwitch: false, leftOnFirebase: false },
    ],
    unclassifiedUserFields: [], stats: {} as MigrationReport['stats'],
    media: { refs: 3, checked: 3, missing: [], bytes: 2048 },
    estimatedBytes: { recordsPlaintext: 1000, vaultObjects: 2000 },
    delta: { ran: true, strategy: {}, recordsWritten: 0, tombstones: 0, journalsIndexAvailable: true },
    firestoreReads: { thisRun: 500, cumulative: 500, probes: 10, copy: 480, delta: 10, estimatedRemaining: 0, formula: '' },
    blockers: [], steps: ['vault header written', 'switched'],
    ...extra,
  }
}

describe('migration screen', () => {
  it('offers one Migrate button and a dry run, and nothing else, before a run', () => {
    const p = props()
    render(<MigrationView {...p} />)
    expect(screen.getAllByRole('button').map((b) => b.textContent)).toEqual(['Migrate', 'Dry run (reads only, writes nothing)'])
    fireEvent.click(screen.getByRole('button', { name: 'Migrate' }))
    expect(p.onMigrate).toHaveBeenCalledTimes(1)
    fireEvent.click(screen.getByRole('button', { name: /^Dry run/ }))
    expect(p.onDryRun).toHaveBeenCalledTimes(1)
    expect(screen.queryByText('Roll back')).toBeNull()
    expect(screen.getByText(/graph suggestions and decisions, and the info archive stay on Firebase/)).toBeTruthy()
  })

  it('asks for the recovery code and shows no action while the journal is locked', () => {
    render(<MigrationView {...props({ unlocked: false, hasRun: true })} />)
    expect(screen.getByText(/Unlock your journal/)).toBeTruthy()
    expect(screen.queryAllByRole('button')).toEqual([])
  })

  it('shows each stage with its state and counts while a migration runs', () => {
    let progress = startProgress('migrate')
    progress = applyEvent(progress, { phase: 'probe', step: 'unmapped-counted', reads: 10, source: counts })
    progress = applyEvent(progress, { phase: 'copy', step: 'checkpoint', collection: 'chats', revision: 5, reads: 320, source: counts })
    const p = props({ busy: 'migrate', hasRun: true, stages: { mode: 'migrate', reads: progress.reads, rows: stageRows(progress, 'running') } })
    render(<MigrationView {...p} />)
    const rows = screen.getAllByRole('listitem')
    expect(rows.map((r) => r.getAttribute('data-state'))).toEqual(['done', 'active', 'pending', 'pending', 'pending', 'pending', 'pending'])
    expect(within(rows[1]).getByText(/412 entries, 48 conversations, 3,210 messages, 30 reports, 85 memories copied\. Now: conversations\. Vault revision 5\./)).toBeTruthy()
    expect(within(rows[1]).getByText(/in progress/)).toBeTruthy()
    expect(screen.getByText('320 Firestore reads so far')).toBeTruthy()
    // Both actions are locked while it runs. Stop is offered.
    expect((screen.getByRole('button', { name: 'Migrating' }) as HTMLButtonElement).disabled).toBe(true)
    expect((screen.getByRole('button', { name: /^Dry run/ }) as HTMLButtonElement).disabled).toBe(true)
    fireEvent.click(screen.getByRole('button', { name: 'Stop at the next step' }))
    expect(p.onStop).toHaveBeenCalled()
    expect(screen.queryByText('Roll back')).toBeNull()
  })

  it('offers to continue an unfinished run after a reload, with the stages it reached', () => {
    const progress = { ...startProgress('migrate', 2, counts), revision: 9, reads: 400 }
    render(<MigrationView {...props({ hasRun: true, stages: { mode: 'migrate', reads: 400, rows: stageRows(progress, 'paused') } })} />)
    expect(screen.getByRole('button', { name: 'Continue migration' })).toBeTruthy()
    expect(screen.getByText(/started in this browser is not finished/)).toBeTruthy()
    expect(screen.getAllByRole('listitem').slice(0, 3).map((r) => r.getAttribute('data-state'))).toEqual(['done', 'done', 'paused'])
    expect(screen.getByRole('button', { name: 'Roll back' })).toBeTruthy()
  })

  it('asks once before older versions stop saving, with the verified counts', () => {
    const p = props({ busy: 'migrate', hasRun: true, fenceQuestion: { source: counts, vault: { ...counts, message: 3209 } } })
    render(<MigrationView {...p} />)
    const dialog = screen.getByRole('alertdialog')
    expect(within(dialog).getByText('3,210')).toBeTruthy()
    expect(within(dialog).getByText('3,209')).toBeTruthy()
    fireEvent.click(within(dialog).getByRole('button', { name: 'Stop older versions from saving and switch' }))
    expect(p.onAnswerFence).toHaveBeenCalledWith(true)
    fireEvent.click(within(dialog).getByRole('button', { name: /^Not now/ }))
    expect(p.onAnswerFence).toHaveBeenCalledWith(false)
  })

  it('states a failure in plain words above the technical detail', () => {
    render(
      <MigrationView
        {...props({
          failure: { reason: 'Storage refused a request (status 403).', detail: 'VaultStorageError: Storage get of vault/vault.json failed with status 403' },
          report: report({ outcome: 'failed', vault: null, error: 'x' }),
        })}
      />,
    )
    const alert = screen.getByRole('alert')
    expect(within(alert).getByText('Storage refused a request (status 403).')).toBeTruthy()
    expect(within(alert).getByText(/Technical detail: VaultStorageError/)).toBeTruthy()
    expect(screen.getByText('Failed. The account is still on Firestore.')).toBeTruthy()
  })

  it('lists what blocks a switch', () => {
    render(<MigrationView {...props({ report: report({ outcome: 'blocked', blockers: [{ code: 'quarantine', message: '2 document(s) could not be decoded or decrypted.' }] }) })} />)
    expect(screen.getByText('What blocks the switch (1)')).toBeTruthy()
    expect(screen.getByText('2 document(s) could not be decoded or decrypted.')).toBeTruthy()
  })

  it('reports what stays on Firebase without calling it a blocker', () => {
    render(<MigrationView {...props({ account: 'vault', hasRun: true, report: report() })} />)
    expect(screen.getByText('Done. This account now reads and writes its vault.')).toBeTruthy()
    expect(screen.getByText('Persona conversations: 4 documents')).toBeTruthy()
    expect(screen.getByText('Persona memories: cannot be counted from this page')).toBeTruthy()
    expect(screen.getByText('2 other collections are empty')).toBeTruthy()
    expect(screen.getByText('Graph source registry: 7 documents')).toBeTruthy()
    expect(screen.queryByText(/blocks the switch/)).toBeNull()
    // Already on the vault: nothing to migrate, roll back stays within reach.
    expect(screen.getByText('This account is on its vault. There is nothing to migrate.')).toBeTruthy()
    expect(screen.queryByRole('button', { name: 'Migrate' })).toBeNull()
  })

  it('confirms a roll back before calling it', () => {
    const p = props({ hasRun: true })
    render(<MigrationView {...p} />)
    fireEvent.click(screen.getByRole('button', { name: 'Roll back' }))
    expect(p.onRollBack).not.toHaveBeenCalled()
    fireEvent.click(screen.getByRole('button', { name: 'Roll back to Firestore' }))
    expect(p.onRollBack).toHaveBeenCalledTimes(1)
  })

  it('says so when the server refuses the account, and offers nothing', () => {
    render(<MigrationView {...props({ account: 'unavailable' })} />)
    expect(screen.getByText('Migration is not available for this account. Nothing was changed.')).toBeTruthy()
    expect(screen.queryAllByRole('button')).toEqual([])
  })
})
