// Which store holds an account's journal: Firestore or the vault.
//
// The answer comes from `GET /v1/vault/account`, asked once per account and
// session and remembered until the account changes. Three outcomes:
//
//   firestore    The account was never moved. Every data function delegates to
//                the existing Firestore module, unchanged.
//   vault        The account was switched. Data functions use the vault
//                repositories. The device remembers this.
//   unavailable  The account is known to be on the vault, but the route failed,
//                answered 503, or no longer knows the account. A switched
//                account is fenced in Firestore: its old documents are frozen
//                and its writes refused there. Falling back would show stale
//                entries and lose new ones, so nothing is read or written and
//                the UI shows that the journal is unavailable.
//
// An account this device has never seen on the vault uses Firestore when the
// route fails: for those accounts the route is only a question, and the app
// must keep working when the answer does not arrive.

import type { AccountResponse, VaultAccount } from '@/lib/vault/sync/catalogClient'
import type { VaultSession } from '@/lib/vault/repo/session'

export type UnavailableReason =
  /** The account route could not be reached or failed. */
  | 'unreachable'
  /** The API answered 503: no catalog configured or reachable. */
  | 'vault_unavailable'
  /** The API no longer lists this account as a vault account, without a recorded rollback. */
  | 'account_missing'

export type BackendState =
  | { kind: 'firestore' }
  | { kind: 'vault'; account: VaultAccount }
  | { kind: 'unavailable'; reason: UnavailableReason }

/** A data function was called for a vault account whose store cannot be reached. */
export class JournalUnavailableError extends Error {
  readonly reason: UnavailableReason
  constructor(reason: UnavailableReason) {
    super('The journal is unavailable right now. Nothing was read or changed.')
    this.name = 'JournalUnavailableError'
    this.reason = reason
  }
}

export function isJournalUnavailable(e: unknown): e is JournalUnavailableError {
  return e instanceof JournalUnavailableError || (e as { name?: string })?.name === 'JournalUnavailableError'
}

export interface BackendDeps {
  /** The signed-in account, or null. */
  currentUid: () => string | null
  /** `GET /v1/vault/account` for that account. Throws on any failure; `status` 503 marks an unavailable catalog. */
  fetchAccount: (uid: string) => Promise<AccountResponse>
  /** What this device last learned about the account. Survives reloads. */
  lastKnown: {
    get: (uid: string) => Promise<'vault' | 'firestore' | undefined>
    set: (uid: string, backend: 'vault' | 'firestore') => Promise<void>
  }
  /** The vault session of the account, created on first use. */
  openSession: (uid: string, account: VaultAccount) => Promise<VaultSession>
  now?: () => number
  /** How long a failed lookup is reused before the route is asked again. Default 30 s. */
  retryMs?: number
}

interface Cached {
  promise: Promise<BackendState>
  settled: BackendState | null
  /** When set, the entry is retried after this time. */
  expiresAt: number | null
}

export class BackendResolver {
  private readonly deps: BackendDeps
  private readonly cache = new Map<string, Cached>()
  private readonly listeners = new Set<(uid: string, state: BackendState) => void>()

  constructor(deps: BackendDeps) {
    this.deps = deps
  }

  private now(): number {
    return (this.deps.now ?? Date.now)()
  }

  /** Called whenever an account's backend is determined. Returns the unsubscribe function. */
  subscribe(listener: (uid: string, state: BackendState) => void): () => void {
    this.listeners.add(listener)
    return () => this.listeners.delete(listener)
  }

  /** The backend of the signed-in account, if already determined in this session. */
  peek(): BackendState | null {
    const uid = this.deps.currentUid()
    if (!uid) return { kind: 'firestore' }
    const cached = this.cache.get(uid)
    if (!cached?.settled) return null
    if (cached.expiresAt !== null && cached.expiresAt <= this.now()) return null
    return cached.settled
  }

  /** The backend of the signed-in account. Asks the API on first use per account. */
  resolve(): Promise<BackendState> {
    const uid = this.deps.currentUid()
    // Signed out: the Firestore functions report that themselves.
    if (!uid) return Promise.resolve({ kind: 'firestore' })
    const cached = this.cache.get(uid)
    if (cached && (cached.expiresAt === null || cached.expiresAt > this.now())) return cached.promise
    const entry: Cached = { promise: Promise.resolve({ kind: 'firestore' }), settled: null, expiresAt: null }
    entry.promise = this.load(uid).then(({ state, transient }) => {
      entry.settled = state
      entry.expiresAt = transient ? this.now() + (this.deps.retryMs ?? 30_000) : null
      for (const listener of [...this.listeners]) listener(uid, state)
      return state
    })
    this.cache.set(uid, entry)
    return entry.promise
  }

  private async load(uid: string): Promise<{ state: BackendState; transient: boolean }> {
    let wasVault = false
    try {
      wasVault = (await this.deps.lastKnown.get(uid)) === 'vault'
    } catch {
      // The device record could not be read. Treated as "never seen on the vault".
    }
    let account: AccountResponse
    try {
      account = await this.deps.fetchAccount(uid)
    } catch (err) {
      if (!wasVault) return { state: { kind: 'firestore' }, transient: true }
      const reason: UnavailableReason = (err as { status?: number })?.status === 503 ? 'vault_unavailable' : 'unreachable'
      return { state: { kind: 'unavailable', reason }, transient: true }
    }
    if (account.backend === 'vault') {
      try {
        await this.deps.lastKnown.set(uid, 'vault')
      } catch {
        // Without the device record a later outage is treated as a first visit. Nothing to do here.
      }
      return { state: { kind: 'vault', account }, transient: false }
    }
    if (wasVault) {
      // A recorded rollback is the only way back to Firestore. A plain
      // "firestore" answer for a known vault account means the API lost its
      // catalog (it answers that for every account when no database is set).
      if (account.migrationState === 'rolled_back') {
        await this.deps.lastKnown.set(uid, 'firestore').catch(() => {})
        return { state: { kind: 'firestore' }, transient: false }
      }
      return { state: { kind: 'unavailable', reason: 'account_missing' }, transient: true }
    }
    return { state: { kind: 'firestore' }, transient: false }
  }

  /** The vault session for a resolved vault state. */
  session(state: Extract<BackendState, { kind: 'vault' }>): Promise<VaultSession> {
    const uid = this.deps.currentUid()
    if (!uid) return Promise.reject(new JournalUnavailableError('unreachable'))
    return this.deps.openSession(uid, state.account)
  }

  /** Forget what was determined, for one account or all. Called when the signed-in account changes. */
  forget(uid?: string): void {
    if (uid === undefined) this.cache.clear()
    else this.cache.delete(uid)
  }

  /** Ask the API again now, for example from a "try again" button. */
  recheck(): Promise<BackendState> {
    const uid = this.deps.currentUid()
    if (uid) this.cache.delete(uid)
    return this.resolve()
  }
}
