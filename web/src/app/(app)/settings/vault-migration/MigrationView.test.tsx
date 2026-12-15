// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen } from '@testing-library/react'
import MigrationView, { type MigrationViewProps } from './MigrationView'
import { stageIndex, stageRows, type RunView } from './run'

afterEach(cleanup)

const run = (extra: Partial<RunView> = {}): RunView => ({
  runId: 'r1', state: 'running', stage: 'copying_entries', done: 120, total: 412, error: null, dryRun: false, ...extra,
})

function props(extra: Partial<MigrationViewProps> = {}): MigrationViewProps {
  return {
    account: 'firestore', working: false, sending: null, view: null, rows: null, failure: null,
    onMigrate: vi.fn(), onDryRun: vi.fn(), ...extra,
  }
}

describe('MigrationView', () => {
  it('offers one Migrate button and a dry run, and nothing that asks for a confirmation', () => {
    const p = props()
    render(<MigrationView {...p} />)
    fireEvent.click(screen.getByRole('button', { name: 'Migrate' }))
    fireEvent.click(screen.getByRole('button', { name: /^Dry run/ }))
    expect(p.onMigrate).toHaveBeenCalledTimes(1)
    expect(p.onDryRun).toHaveBeenCalledTimes(1)
    expect(screen.getAllByRole('button')).toHaveLength(2)
    expect(screen.queryByRole('alertdialog')).toBeNull()
    expect(screen.queryByText(/Confirm/)).toBeNull()
  })

  it('shows progress by stage with counts and disables the buttons while a run works', () => {
    const view = run()
    render(<MigrationView {...props({ working: true, view, rows: stageRows(view, stageIndex(view.stage)) })} />)
    expect(screen.getByRole('button', { name: 'Migrating' }).hasAttribute('disabled')).toBe(true)
    expect(screen.getByRole('button', { name: /^Dry run/ }).hasAttribute('disabled')).toBe(true)
    expect(screen.getByText('120 of 412 entries')).toBeTruthy()
    const active = document.querySelector('[data-state="active"]')!
    expect(active.getAttribute('data-stage')).toBe('copying_entries')
    expect(document.querySelectorAll('[data-state="done"]')).toHaveLength(2)
  })

  it('says that an interrupted run continues', () => {
    const view = run({ state: 'interrupted' })
    render(<MigrationView {...props({ working: true, view, rows: stageRows(view, 0) })} />)
    expect(screen.getByText(/continues from its last checkpoint/)).toBeTruthy()
  })

  it('shows the failure reason in plain words and lets the run be started again', () => {
    const view = run({ state: 'failed', stage: 'verifying', error: 'Some media files of this account are missing from storage.' })
    render(<MigrationView {...props({ view, rows: stageRows(view, 0), failure: view.error })} />)
    expect(screen.getByRole('alert').textContent).toMatch(/media files of this account are missing/)
    expect(document.querySelector('[data-state="failed"]')!.getAttribute('data-stage')).toBe('verifying')
    expect(screen.getByRole('button', { name: 'Migrate' }).hasAttribute('disabled')).toBe(false)
  })

  it('labels a dry run and its clean end', () => {
    const view = run({ state: 'done', dryRun: true, stage: 'verifying' })
    render(<MigrationView {...props({ view, rows: stageRows(view, 0) })} />)
    expect(screen.getByText('Dry run progress')).toBeTruthy()
    expect(screen.getByText(/Nothing was written/)).toBeTruthy()
  })

  it('shows only the status for an account on its vault', () => {
    render(<MigrationView {...props({ account: 'vault' })} />)
    expect(screen.getByText(/This account is on its vault/)).toBeTruthy()
    expect(screen.queryAllByRole('button')).toEqual([])
  })
})
