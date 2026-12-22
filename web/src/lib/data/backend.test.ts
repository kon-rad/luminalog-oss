import { describe, expect, it, vi } from 'vitest'
import type { AccountResponse, VaultAccount } from '@/lib/vault/sync/catalogClient'
import { VaultUnavailableError, CatalogNetworkError } from '@/lib/vault/sync/catalogClient'
import { BackendResolver, type BackendDeps } from './backend'

const VAULT: VaultAccount = {
  backend: 'vault',
  migrationState: 'switched',
  storageGeneration: 1,
  storageKind: 'argo_s3',
  vaultId: 'v-1',
  headRevision: 3,
  headManifestSha256: 'ab'.repeat(32),
  writesPaused: false,
  minFormatVersion: 1,
  root: 'users/alice/',
}
const FIRESTORE: AccountResponse = { backend: 'firestore', migrationState: 'none' }

function setup(answer: () => Promise<AccountResponse>, known: Record<string, 'vault' | 'firestore'> = {}) {
  const state = { uid: 'alice' as string | null, now: 1_000_000, known: { ...known } }
  const fetchAccount = vi.fn((_uid: string) => answer())
  const deps: BackendDeps = {
    currentUid: () => state.uid,
    fetchAccount,
    lastKnown: {
      get: async (uid) => state.known[uid],
      set: async (uid, backend) => {
        state.known[uid] = backend
      },
    },
    openSession: vi.fn(),
    now: () => state.now,
    retryMs: 30_000,
  }
  return { resolver: new BackendResolver(deps), fetchAccount, state }
}

describe('backend resolver', () => {
  it('rejects an account result from before a sign-out or account switch', async () => {
    const { resolver, state } = setup(async () => VAULT)
    const result = await resolver.resolve()
    if (result.kind !== 'vault') throw new Error('Expected the fixture vault')
    state.uid = 'bob'
    await expect(resolver.session(result)).rejects.toThrow('unavailable')
    resolver.forget()
    state.uid = 'alice'
    await expect(resolver.session(result)).rejects.toThrow('unavailable')
  })

  it('asks once per session and account, however many callers', async () => {
    const { resolver, fetchAccount } = setup(async () => FIRESTORE)
    const [a, b] = await Promise.all([resolver.resolve(), resolver.resolve()])
    expect(a).toEqual({ kind: 'firestore' })
    expect(b).toEqual({ kind: 'firestore' })
    await resolver.resolve()
    expect(fetchAccount).toHaveBeenCalledTimes(1)
    expect(resolver.peek()).toEqual({ kind: 'firestore' })
  })

  it('a vault answer selects the vault and is remembered on the device', async () => {
    const { resolver, state } = setup(async () => VAULT)
    expect(await resolver.resolve()).toEqual({ kind: 'vault', account: VAULT })
    expect(state.known.alice).toBe('vault')
  })

  it('re-checks when the signed-in account changes and keeps the answers apart', async () => {
    const { resolver, fetchAccount, state } = setup(async () => (state.uid === 'alice' ? VAULT : FIRESTORE))
    expect((await resolver.resolve()).kind).toBe('vault')
    state.uid = 'bob'
    expect(resolver.peek()).toBeNull()
    expect((await resolver.resolve()).kind).toBe('firestore')
    expect(fetchAccount.mock.calls.map((c) => c[0])).toEqual(['alice', 'bob'])
    expect(state.known).toEqual({ alice: 'vault' })
    resolver.forget()
    state.uid = 'alice'
    expect((await resolver.resolve()).kind).toBe('vault')
    expect(fetchAccount).toHaveBeenCalledTimes(3)
  })

  it('an account never seen on the vault fails closed when the route fails, and asks again later', async () => {
    let fail = true
    const { resolver, fetchAccount, state } = setup(async () => {
      if (fail) throw new CatalogNetworkError()
      return VAULT
    })
    expect(await resolver.resolve()).toEqual({ kind: 'unavailable', reason: 'unreachable' })
    expect(state.known.alice).toBeUndefined()
    // Reused inside the retry window, asked again after it.
    await resolver.resolve()
    expect(fetchAccount).toHaveBeenCalledTimes(1)
    fail = false
    state.now += 30_001
    expect((await resolver.resolve()).kind).toBe('vault')
  })

  it('an account never seen on the vault fails closed on a 503', async () => {
    const { resolver } = setup(async () => {
      throw new VaultUnavailableError()
    })
    expect(await resolver.resolve()).toEqual({ kind: 'unavailable', reason: 'vault_unavailable' })
  })

  it('a known vault account is unavailable, never Firestore, when the route cannot be reached', async () => {
    const { resolver } = setup(
      async () => {
        throw new CatalogNetworkError()
      },
      { alice: 'vault' },
    )
    expect(await resolver.resolve()).toEqual({ kind: 'unavailable', reason: 'unreachable' })
  })

  it('a known vault account is unavailable, never Firestore, on a 503', async () => {
    const { resolver } = setup(
      async () => {
        throw new VaultUnavailableError()
      },
      { alice: 'vault' },
    )
    expect(await resolver.resolve()).toEqual({ kind: 'unavailable', reason: 'vault_unavailable' })
  })

  it('a known vault account is unavailable when the API answers "firestore" without a recorded rollback', async () => {
    // An API without its catalog database answers this for every account.
    const { resolver, state } = setup(async () => FIRESTORE, { alice: 'vault' })
    expect(await resolver.resolve()).toEqual({ kind: 'unavailable', reason: 'account_missing' })
    expect(state.known.alice).toBe('vault')
  })

  it('a recorded rollback is the only way back to Firestore', async () => {
    const { resolver, state } = setup(async () => ({ backend: 'firestore', migrationState: 'rolled_back' }) as AccountResponse, {
      alice: 'vault',
    })
    expect(await resolver.resolve()).toEqual({ kind: 'firestore' })
    expect(state.known.alice).toBe('firestore')
  })

  it('recovers from unavailable once the route answers again', async () => {
    let fail = true
    const { resolver, state } = setup(
      async () => {
        if (fail) throw new CatalogNetworkError()
        return VAULT
      },
      { alice: 'vault' },
    )
    expect((await resolver.resolve()).kind).toBe('unavailable')
    fail = false
    expect((await resolver.resolve()).kind).toBe('unavailable')
    expect((await resolver.recheck()).kind).toBe('vault')
    state.now += 60_000
    expect(resolver.peek()?.kind).toBe('vault')
  })

  it('tells subscribers what was determined, and treats a signed-out caller as Firestore without asking', async () => {
    const { resolver, fetchAccount, state } = setup(async () => VAULT)
    const seen: string[] = []
    resolver.subscribe((uid, s) => seen.push(`${uid}:${s.kind}`))
    await resolver.resolve()
    expect(seen).toEqual(['alice:vault'])
    state.uid = null
    expect(await resolver.resolve()).toEqual({ kind: 'firestore' })
    expect(fetchAccount).toHaveBeenCalledTimes(1)
  })
})
