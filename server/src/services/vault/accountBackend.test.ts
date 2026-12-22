import { afterEach, describe, expect, it, vi } from 'vitest'
import { MemoryCatalogStore } from './catalogStore.memory'
import {
  ACCOUNT_BACKEND_TTL_MS,
  _setVaultCatalogForTests,
  accountBackend,
  forgetAccountBackend,
  isLocalModelConversation,
  vaultCatalogConfigured,
  vaultConversation,
} from './accountBackend'
import { commitItems, countingCatalog, switchToVault, unreachableCatalog, vaultStoreWith } from './vaultFixture'

afterEach(() => {
  _setVaultCatalogForTests()
  vi.unstubAllEnvs()
})

describe('accountBackend without a catalog database', () => {
  it("rejects and never loads the pool or the configuration", async () => {
    vi.stubEnv('JOURNAL_DATABASE_URL', '')
    expect(vaultCatalogConfigured()).toBe(false)
    // Importing the configuration without its required variables would end the
    // test process, so reaching this assertion proves nothing was loaded.
    await expect(accountBackend('alice')).rejects.toThrow('vault catalog is not configured')
  })

  it("rejects when the accessor reports no catalog", async () => {
    const getStore = vi.fn(() => null)
    _setVaultCatalogForTests(getStore)
    await expect(accountBackend('alice')).rejects.toThrow('vault catalog is not configured')
  })
})

describe('accountBackend with a catalog', () => {
  it("answers 'firestore' for a user without a catalog account and 'vault' after the switch", async () => {
    const store = new MemoryCatalogStore()
    _setVaultCatalogForTests(() => store)
    await expect(accountBackend('alice')).resolves.toBe('firestore')
    await switchToVault(store, 'bob')
    await expect(accountBackend('bob')).resolves.toBe('vault')
  })

  it('reads the catalog once per uid per interval, also for concurrent callers', async () => {
    const counted = countingCatalog(await vaultStoreWith('alice'))
    _setVaultCatalogForTests(() => counted.store)
    const t0 = 1_000_000
    await Promise.all([accountBackend('alice', t0), accountBackend('alice', t0), accountBackend('alice', t0 + 5)])
    await accountBackend('alice', t0 + ACCOUNT_BACKEND_TTL_MS - 1)
    expect(counted.getAccount()).toBe(1)
    await accountBackend('alice', t0 + ACCOUNT_BACKEND_TTL_MS)
    expect(counted.getAccount()).toBe(2)
    await accountBackend('carol', t0)
    expect(counted.getAccount()).toBe(3)
  })

  it('notices a switched account once the interval has passed', async () => {
    const store = new MemoryCatalogStore()
    _setVaultCatalogForTests(() => store)
    await expect(accountBackend('alice', 0)).resolves.toBe('firestore')
    await switchToVault(store, 'alice')
    await expect(accountBackend('alice', 1)).resolves.toBe('firestore')
    await expect(accountBackend('alice', ACCOUNT_BACKEND_TTL_MS)).resolves.toBe('vault')
  })

  it('forgets one user on request', async () => {
    const counted = countingCatalog(await vaultStoreWith('alice'))
    _setVaultCatalogForTests(() => counted.store)
    await accountBackend('alice', 0)
    forgetAccountBackend('alice')
    await accountBackend('alice', 1)
    expect(counted.getAccount()).toBe(2)
  })

  it('rejects when the catalog is unreachable and does not cache the failure', async () => {
    const down = unreachableCatalog()
    _setVaultCatalogForTests(() => down.store)
    await expect(accountBackend('alice', 0)).rejects.toThrow('unavailable')
    await expect(accountBackend('alice', 1)).rejects.toThrow('unavailable')
    expect(down.calls()).toBe(2)
  })
})

describe('vaultConversation', () => {
  it('returns a live conversation of the owner only', async () => {
    const store = await vaultStoreWith('alice', [
      { itemId: 'chat-1' },
      { itemId: 'entry-1', itemType: 'entry' },
      { itemId: 'chat-gone', deleted: true },
    ])
    await switchToVault(store, 'bob')
    await commitItems(store, 'bob', [{ itemId: 'chat-bob' }])
    _setVaultCatalogForTests(() => store)
    expect((await vaultConversation('alice', 'chat-1'))?.itemId).toBe('chat-1')
    expect(await vaultConversation('alice', 'entry-1')).toBeUndefined()
    expect(await vaultConversation('alice', 'chat-gone')).toBeUndefined()
    expect(await vaultConversation('alice', 'chat-bob')).toBeUndefined()
    expect(await vaultConversation('alice', 'unknown')).toBeUndefined()
    expect(await vaultConversation('alice', 'a/b')).toBeUndefined()
  })

  it('rejects when the catalog is unreachable or absent', async () => {
    _setVaultCatalogForTests(() => unreachableCatalog().store)
    await expect(vaultConversation('alice', 'chat-1')).rejects.toThrow()
    _setVaultCatalogForTests(() => null)
    await expect(vaultConversation('alice', 'chat-1')).rejects.toThrow('not configured')
  })
})

describe('isLocalModelConversation', () => {
  const item = (flags: Record<string, unknown>) => ({ flags } as any)
  it('treats any localModel flag other than false as marked', () => {
    expect(isLocalModelConversation(item({}))).toBe(false)
    expect(isLocalModelConversation(item({ localModel: false }))).toBe(false)
    expect(isLocalModelConversation(item({ localModel: true }))).toBe(true)
    expect(isLocalModelConversation(item({ localModel: null }))).toBe(true)
    expect(isLocalModelConversation(item({ localModel: 'fixture' }))).toBe(true)
  })
})
