import { beforeEach, describe, expect, it, vi } from 'vitest'

const state = vi.hoisted(() => ({
  user: null as { uid: string; getIdToken: (force: boolean) => Promise<string> } | null,
  listeners: [] as ((user: { uid: string } | null) => void)[],
}))

vi.mock('@/lib/firebase', () => ({
  auth: {
    get currentUser() {
      return state.user
    },
  },
}))
vi.mock('firebase/auth', () => ({
  onAuthStateChanged: (_auth: unknown, listener: (user: { uid: string } | null) => void) => {
    state.listeners.push(listener)
    return () => {
      state.listeners = state.listeners.filter((l) => l !== listener)
    }
  },
}))

import { AccountChangedError } from './objectUrls'
import { createSessionVaultStore } from './sessionStore'

function signIn(uid: string | null): void {
  state.user = uid === null ? null : { uid, getIdToken: async () => `token-${uid}` }
  for (const listener of [...state.listeners]) listener(state.user)
}

beforeEach(() => {
  state.user = null
  state.listeners = []
  vi.unstubAllGlobals()
})

describe('createSessionVaultStore', () => {
  it('needs a signed-in user', () => {
    expect(() => createSessionVaultStore()).toThrow(AccountChangedError)
  })

  it('sends the user ID token to the same-origin route', async () => {
    signIn('user-a')
    const fetchMock = vi.fn(async (..._args: Parameters<typeof fetch>) => Response.json({ error: 'nope' }, { status: 400 }))
    vi.stubGlobal('fetch', fetchMock)
    const store = createSessionVaultStore({ storageGeneration: 2 })
    await expect(store.get('vault/current')).rejects.toMatchObject({ status: 400 })
    expect(fetchMock).toHaveBeenCalledTimes(1)
    const [url, init] = fetchMock.mock.calls[0]
    expect(url).toBe('/api/vault/object-urls')
    expect(init!.headers).toEqual({ authorization: 'Bearer token-user-a', 'content-type': 'application/json' })
    expect(JSON.parse(String(init!.body))).toEqual({ storageGeneration: 2, objects: [{ key: 'vault/current', op: 'get' }] })
  })

  it('a migration store states the vault format and names its run on the same route', async () => {
    signIn('user-a')
    const fetchMock = vi.fn(async (..._args: Parameters<typeof fetch>) => Response.json({ error: 'nope' }, { status: 400 }))
    vi.stubGlobal('fetch', fetchMock)
    const store = createSessionVaultStore({ formatVersion: 1, migrationRunId: 'run-1' })
    await expect(store.get('vault/current')).rejects.toMatchObject({ status: 400 })
    const [url, init] = fetchMock.mock.calls[0]
    expect(url).toBe('/api/vault/object-urls')
    expect(init!.headers).toEqual({
      authorization: 'Bearer token-user-a',
      'content-type': 'application/json',
      'x-argo-vault-format': '1',
    })
    expect(JSON.parse(String(init!.body))).toEqual({ objects: [{ key: 'vault/current', op: 'get' }], migrationRunId: 'run-1' })
  })

  it('closes on sign-out and stays closed when another account signs in', async () => {
    signIn('user-a')
    const fetchMock = vi.fn()
    vi.stubGlobal('fetch', fetchMock)
    const store = createSessionVaultStore()
    expect(store.active).toBe(true)
    signIn('user-a')
    expect(store.active).toBe(true)

    signIn(null)
    expect(store.active).toBe(false)
    expect(state.listeners).toHaveLength(0)
    signIn('user-b')
    await expect(store.get('vault/current')).rejects.toBeInstanceOf(AccountChangedError)
    signIn('user-a')
    await expect(store.get('vault/current')).rejects.toBeInstanceOf(AccountChangedError)
    expect(fetchMock).not.toHaveBeenCalled()
  })
})
