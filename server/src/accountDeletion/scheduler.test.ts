import { describe, expect, it, vi } from 'vitest'
import { createDeletionScheduler, deletionRuntimeReadiness } from './scheduler'
import type { DeletionActions, DeletionStore } from './job'

describe('deletion scheduler readiness', () => {
  it('does not report ready while coverage and drain are unresolved', () => {
    expect(deletionRuntimeReadiness().ready).toBe(false)
    expect(deletionRuntimeReadiness().reasons.length).toBeGreaterThan(0)
  })
  it('does not launch overlapping scheduler passes', async () => {
    let release!: () => void
    const waiting = new Promise<void>(resolve => { release = resolve })
    const due = vi.fn(async () => { await waiting; return [] })
    const scheduler = createDeletionScheduler({} as DeletionStore, {} as DeletionActions, due)
    const first = scheduler.runOnce()
    await scheduler.runOnce()
    expect(due).toHaveBeenCalledOnce()
    release()
    await first
  })
})
