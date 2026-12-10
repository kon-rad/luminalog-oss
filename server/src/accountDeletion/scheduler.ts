import { randomUUID } from 'node:crypto'
import type { DeletionActions, DeletionStore } from './job'
import { runDeletionStep } from './job'

/** Supply UIDs from a durable due-jobs query. Completed jobs must not be returned;
 * the production query/index and in-flight writer drain are not yet implemented. */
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

/** Never enable the destructive route until the unimplemented coverage and
 * cross-store drain are replaced by concrete, tested readiness guarantees. */
export function deletionRuntimeReadiness(): { ready: false; reasons: string[] } {
  return { ready: false, reasons: [
    'complete production data inventory and provider retention are unverified',
    'in-flight admin writers and signed uploads are not durably drained',
    'scheduler persistence and authenticated end-to-end deletion are unverified',
  ] }
}
