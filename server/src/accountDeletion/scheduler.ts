import { randomUUID } from 'node:crypto'
import type { DeletionActions, DeletionStore } from './job'
import { runDeletionStep } from './job'

/** Supply UIDs from a durable due-jobs query. Completed jobs must not be returned. */
export type DueJobs = (nowMs: number) => Promise<string[]>
export function createDeletionScheduler(
  store: DeletionStore, actions: DeletionActions, dueJobs: DueJobs,
  now: () => number = Date.now,
) {
  let running = false
  return {
    async runOnce(): Promise<void> {
      if (running) return
      running = true
      try {
        for (const uid of await dueJobs(now())) {
          await runDeletionStep(store, actions, uid, randomUUID(), now())
        }
      } finally { running = false }
    },
  }
}
