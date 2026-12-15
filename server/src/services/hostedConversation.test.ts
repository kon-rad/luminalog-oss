import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

const getAll = vi.fn()
vi.mock('../middleware/firebaseAuth', () => ({
  db: { collection: (name: string) => ({ doc: (id: string) => ({ id, path: `${name}/${id}` }) }), getAll: (...a: any[]) => getAll(...a) },
}))

import { hostedConversationBinding, permitsHostedConversation } from './hostedConversation'
import { _setVaultCatalogForTests } from './vault/accountBackend'
import { MemoryCatalogStore } from './vault/catalogStore.memory'
import { countingCatalog, unreachableCatalog, vaultStoreWith } from './vault/vaultFixture'

const snapshot = (data: Record<string, unknown> | undefined, seconds = 7) =>
  ({ data: () => data, createTime: { seconds, nanoseconds: 3 } })

beforeEach(() => {
  getAll.mockReset()
  vi.spyOn(console, 'error').mockImplementation(() => undefined)
})
afterEach(() => {
  _setVaultCatalogForTests()
  vi.restoreAllMocks()
})

describe('hosted conversation check, Firestore account', () => {
  it.each([
    ['no catalog database', () => null],
    ['a catalog without an account for the user', () => new MemoryCatalogStore()],
  ])('reads the chat document exactly once with %s', async (_, getStore) => {
    _setVaultCatalogForTests(getStore)
    getAll.mockResolvedValue([snapshot({ userId: 'alice' })])
    expect(await permitsHostedConversation('alice', 'chat-1')).toBe(true)
    expect(await hostedConversationBinding('alice', 'chat-1')).toBe('7:3')
    expect(getAll).toHaveBeenCalledTimes(2)
    expect(getAll.mock.calls[0][0].path).toBe('chats/chat-1')
    expect(getAll.mock.calls[0][1]).toEqual({ fieldMask: ['userId', 'localModelID'] })
  })

  it.each([
    ['missing', undefined],
    ['owned by another account', { userId: 'bob' }],
    ['marked for a local model', { userId: 'alice', localModelID: null }],
  ])('refuses a document that is %s', async (_, data) => {
    _setVaultCatalogForTests(() => null)
    getAll.mockResolvedValue([snapshot(data)])
    expect(await permitsHostedConversation('alice', 'chat-1')).toBe(false)
  })

  it('reads the named persona collection', async () => {
    _setVaultCatalogForTests(() => null)
    getAll.mockResolvedValue([snapshot({ userId: 'alice' })])
    expect(await permitsHostedConversation('alice', 'chat-1', 'personaChats_dev')).toBe(true)
    expect(getAll.mock.calls[0][0].path).toBe('personaChats_dev/chat-1')
  })

  it('refuses a malformed ID without any read', async () => {
    _setVaultCatalogForTests(() => null)
    expect(await permitsHostedConversation('alice', 'a/b')).toBe(false)
    expect(await permitsHostedConversation('', 'chat-1')).toBe(false)
    expect(getAll).not.toHaveBeenCalled()
  })
})

describe('hosted conversation check, vault account', () => {
  it('permits a live conversation from the catalog with no Firestore read', async () => {
    const counted = countingCatalog(await vaultStoreWith('alice', [{ itemId: 'chat-1', createdAtMs: 1234 }]))
    _setVaultCatalogForTests(() => counted.store)
    expect(await permitsHostedConversation('alice', 'chat-1')).toBe(true)
    expect(await hostedConversationBinding('alice', 'chat-1')).toBe('vault:1234')
    expect(await permitsHostedConversation('alice', 'chat-1', 'personaChats_dev')).toBe(true)
    expect(getAll).not.toHaveBeenCalled()
    // One account read for the interval, one item read per check.
    expect(counted.getAccount()).toBe(1)
    expect(counted.getItems()).toBe(3)
  })

  it.each([
    ['unknown to the catalog', 'chat-unknown'],
    ['deleted', 'chat-deleted'],
    ['flagged for a local model', 'chat-local'],
    ['not a conversation', 'entry-1'],
  ])('refuses a conversation that is %s, as a missing Firestore document is refused', async (_, id) => {
    _setVaultCatalogForTests(() => store)
    expect(await permitsHostedConversation('alice', id)).toBe(false)
    expect(getAll).not.toHaveBeenCalled()
  })
  let store: MemoryCatalogStore
  beforeEach(async () => {
    store = await vaultStoreWith('alice', [
      { itemId: 'chat-1' },
      { itemId: 'chat-deleted', deleted: true },
      { itemId: 'chat-local', flags: { localModel: true } },
      { itemId: 'entry-1', itemType: 'entry' },
    ])
  })

  it('ignores a Firestore document that would say "permitted"', async () => {
    _setVaultCatalogForTests(() => store)
    getAll.mockResolvedValue([snapshot({ userId: 'alice' })])
    expect(await permitsHostedConversation('alice', 'chat-local')).toBe(false)
    expect(getAll).not.toHaveBeenCalled()
  })

  it('fails closed when the account lookup fails: refused, no Firestore fallback', async () => {
    _setVaultCatalogForTests(() => unreachableCatalog().store)
    getAll.mockResolvedValue([snapshot({ userId: 'alice' })])
    expect(await permitsHostedConversation('alice', 'chat-1')).toBe(false)
    expect(await hostedConversationBinding('alice', 'chat-1')).toBeUndefined()
    expect(getAll).not.toHaveBeenCalled()
  })

  it('fails closed when the item read fails after the account was placed on the vault', async () => {
    const broken = new Proxy(store, {
      get: (target, prop, receiver) => prop === 'getItems'
        ? async () => { throw new Error('catalog database is unavailable') }
        : Reflect.get(target, prop, receiver).bind?.(target) ?? Reflect.get(target, prop, receiver),
    })
    _setVaultCatalogForTests(() => broken)
    getAll.mockResolvedValue([snapshot({ userId: 'alice' })])
    expect(await permitsHostedConversation('alice', 'chat-1')).toBe(false)
    expect(getAll).not.toHaveBeenCalled()
  })
})
