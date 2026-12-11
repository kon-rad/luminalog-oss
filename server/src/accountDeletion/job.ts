/** Durable orchestration for account deletion. This module does not expose a route:
 * all storage adapters and the client flow must be verified before activation. */
export const deletionSteps = [
  'mark_revenuecat', 'delete_firestore', 'delete_vectors', 'delete_media',
  'wait_for_upload_expiry', 'final_media_sweep', 'verify_stores', 'delete_auth',
] as const
export type DeletionStep = typeof deletionSteps[number]
export type DeletionJob = {
  uid: string
  step: number
  state: 'pending' | 'running' | 'waiting' | 'failed' | 'completed'
  requestedAtMs: number
  nextAttemptMs: number
  attempts: number
  leaseId?: string
  leaseUntilMs?: number
  lastError?: string
}

export interface DeletionStore {
  get(uid: string): Promise<DeletionJob | null>
  getByReceipt(hash: string, nowMs: number): Promise<DeletionJob | null>
  /** Marker and job must be created atomically. Existing marker cannot be reset. */
  start(uid: string, nowMs: number, receiptHash: string): Promise<DeletionJob>
  claim(uid: string, leaseId: string, nowMs: number, leaseMs: number): Promise<DeletionJob | null>
  updateClaimed(uid: string, leaseId: string, changes: Partial<DeletionJob>): Promise<boolean>
}
export type DeletionActions = Record<Exclude<DeletionStep, 'wait_for_upload_expiry'>, (uid: string) => Promise<void>>
// Firebase custom tokens live for one hour. Wallet sign-in refuses to return
// new tokens after marker creation; wait an additional five minutes for clock
// skew and in-flight Firestore transaction settlement before deleting Auth.
export const UPLOAD_WINDOW_MS = 65 * 60 * 1000

/** Execute at most one idempotent step; the scheduler calls again after the lease/wait. */
export async function runDeletionStep(
  store: DeletionStore, actions: DeletionActions, uid: string, leaseId: string,
  nowMs: number, leaseMs = 5 * 60 * 1000,
): Promise<'not_due' | 'advanced' | 'waiting' | 'failed' | 'completed' | 'lease_lost'> {
  const job = await store.claim(uid, leaseId, nowMs, leaseMs)
  if (!job) return 'not_due'
  const step = deletionSteps[job.step]
  if (!step) throw new Error('Invalid account deletion step')
  if (step === 'wait_for_upload_expiry' && nowMs < job.requestedAtMs + UPLOAD_WINDOW_MS) {
    const saved = await store.updateClaimed(uid, leaseId, {
      state: 'waiting', nextAttemptMs: job.requestedAtMs + UPLOAD_WINDOW_MS,
      leaseId: '', leaseUntilMs: 0,
    })
    return saved ? 'waiting' : 'lease_lost'
  }
  try {
    if (step !== 'wait_for_upload_expiry') await actions[step](uid)
    const last = job.step === deletionSteps.length - 1
    const saved = await store.updateClaimed(uid, leaseId, {
      state: last ? 'completed' : 'pending', step: job.step + 1,
      nextAttemptMs: last ? Number.MAX_SAFE_INTEGER : nowMs, attempts: 0, lastError: '', leaseId: '', leaseUntilMs: 0,
    })
    return saved ? (last ? 'completed' : 'advanced') : 'lease_lost'
  } catch {
    // Do not persist exception messages: provider errors can include sensitive data.
    const attempts = job.attempts + 1
    const delayMs = Math.min(60 * 60 * 1000, 1000 * 2 ** Math.min(attempts, 10))
    const saved = await store.updateClaimed(uid, leaseId, {
      state: 'failed', attempts, nextAttemptMs: nowMs + delayMs,
      lastError: `step_failed:${step}`, leaseId: '', leaseUntilMs: 0,
    })
    return saved ? 'failed' : 'lease_lost'
  }
}
