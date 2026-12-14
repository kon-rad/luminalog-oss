import { beforeEach, describe, expect, it, vi } from 'vitest'
import {
  commit,
  createVault,
  fromHex,
  HEADER_KEY,
  importDek,
  POINTER_KEY,
  PreconditionFailedError,
  readVault,
  seal,
  verifyVault,
  type RecordDraft,
} from '../format'
import { FakeVaultBackend, fixtureObjects, ROUTE } from '../testing/fakeVaultBackend'
import {
  AccountChangedError,
  ListNotSupportedError,
  ObjectUrlError,
  SignedUrlObjectStore,
  VaultStorageError,
} from './index'

const TEST_DEK_HEX = '000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f'
const SEGMENT = (n: number) => `vault/segments/ab/${n.toString(16).padStart(32, '0')}`

let backend: FakeVaultBackend
let account: string | null
let getToken: ReturnType<typeof vi.fn<(force: boolean) => Promise<string>>>

function makeStore(extra: Partial<ConstructorParameters<typeof SignedUrlObjectStore>[0]> = {}): SignedUrlObjectStore {
  return new SignedUrlObjectStore({
    account: 'user-a',
    currentAccount: () => account,
    getToken,
    fetch: backend.fetch,
    now: () => backend.nowMs,
    ...extra,
  })
}

async function entryDraft(dek: CryptoKey, id: string, title: string): Promise<RecordDraft> {
  return {
    t: 'entry',
    id,
    createdAtMs: 1_700_000_000_000,
    updatedAtMs: 1_700_000_000_000,
    entryType: 'text',
    wordCount: 2,
    excludeFromShare: false,
    fields: {
      title: await seal(dek, title, 'journals.title'),
      content: await seal(dek, 'some words', 'journals.content'),
    },
    prompts: [],
    meta: {},
    attachments: [],
    graph: null,
    links: [],
  } as RecordDraft
}

beforeEach(() => {
  backend = new FakeVaultBackend()
  account = 'user-a'
  getToken = vi.fn(async () => 'token-1')
})

describe('object URL requests', () => {
  it('sends only the bearer token and content type to the route, with the storage generation', async () => {
    const store = makeStore({ storageGeneration: 3 })
    expect(await store.get(POINTER_KEY)).toBeNull()
    expect(backend.routeCalls).toHaveLength(1)
    expect(backend.routeCalls[0].headers).toEqual({ authorization: 'Bearer token-1', 'content-type': 'application/json' })
    expect(backend.routeCalls[0].body).toEqual({ storageGeneration: 3, objects: [{ key: POINTER_KEY, op: 'get' }] })
  })

  it('refreshes the token once after a 401', async () => {
    getToken.mockResolvedValueOnce('stale').mockResolvedValueOnce('fresh')
    backend.routeStatusOnce = 401
    const store = makeStore()
    expect(await store.get(POINTER_KEY)).toBeNull()
    expect(getToken.mock.calls).toEqual([[false], [true]])
    expect(backend.routeCalls.map((c) => c.headers.authorization)).toEqual(['Bearer stale', 'Bearer fresh'])
  })

  it('reports a refusal from the route with its code and the key it names', async () => {
    const store = makeStore()
    const err = await store.put(POINTER_KEY, new Uint8Array([1])).catch((e) => e)
    expect(err).toBeInstanceOf(ObjectUrlError)
    expect(err).toMatchObject({ status: 400, code: 'condition_required', key: POINTER_KEY })
    expect(backend.storageCalls).toHaveLength(0)
  })

  it('batches at most 100 objects per call', async () => {
    const store = makeStore()
    const keys = Array.from({ length: 250 }, (_, i) => SEGMENT(i))
    await store.prepareGets(keys)
    expect(backend.routeCalls.map((c) => c.body.objects.length)).toEqual([100, 100, 50])
    expect(backend.routeCalls.flatMap((c) => c.body.objects.map((o) => o.key))).toEqual(keys)
    // The signed URLs are reused: reading the objects asks the route for nothing more.
    expect(await store.getMany(keys.slice(0, 120))).toEqual(new Array(120).fill(null))
    expect(backend.routeCalls).toHaveLength(3)
    expect(backend.storageCalls).toHaveLength(120)
  })

  it('puts requests made in the same turn into one call and asks once for a repeated key', async () => {
    const store = makeStore()
    await Promise.all([store.get(SEGMENT(1)), store.get(SEGMENT(2)), store.get(SEGMENT(1)), store.head(SEGMENT(3))])
    expect(backend.routeCalls).toHaveLength(1)
    expect(backend.routeCalls[0].body.objects).toEqual([
      { key: SEGMENT(1), op: 'get' },
      { key: SEGMENT(2), op: 'get' },
      { key: SEGMENT(3), op: 'head' },
    ])
  })

  it('asks again for a URL that is about to expire', async () => {
    const store = makeStore()
    await store.get(SEGMENT(1))
    backend.nowMs += 900_000 - 10_000
    await store.get(SEGMENT(1))
    expect(backend.routeCalls).toHaveLength(2)
    expect(backend.storageCalls.map((c) => c.status)).toEqual([404, 404])
  })
})

describe('storage requests', () => {
  it('sends exactly the headers the route returned, and returns the ETag storage answered with', async () => {
    const store = makeStore()
    const first = await store.put(POINTER_KEY, new Uint8Array([1, 2, 3]), { ifNoneMatch: '*' })
    const second = await store.put(POINTER_KEY, new Uint8Array([4, 5, 6]), { ifMatch: first.etag })
    await store.put(SEGMENT(1), new Uint8Array([7]), { ifNoneMatch: '*' })
    // No condition asked for an immutable object: the route still signs If-None-Match and the store sends it.
    await store.put(SEGMENT(2), new Uint8Array([8]))
    const read = await store.get(POINTER_KEY)

    expect(backend.headerViolations).toEqual([])
    expect(backend.storageCalls.map((c) => [c.method, c.key, c.headers, c.status])).toEqual([
      ['PUT', POINTER_KEY, { 'content-type': 'application/json', 'if-none-match': '*' }, 200],
      ['PUT', POINTER_KEY, { 'content-type': 'application/json', 'if-match': first.etag }, 200],
      ['PUT', SEGMENT(1), { 'content-type': 'application/octet-stream', 'if-none-match': '*' }, 200],
      ['PUT', SEGMENT(2), { 'content-type': 'application/octet-stream', 'if-none-match': '*' }, 200],
      ['GET', POINTER_KEY, {}, 200],
    ])
    expect(first.etag).toMatch(/^"[0-9a-f]{32}"$/)
    expect(second.etag).toBe(backend.objects.get(POINTER_KEY)!.etag)
    expect(read).toEqual({ bytes: new Uint8Array([4, 5, 6]), etag: second.etag })
    expect(await store.head(POINTER_KEY)).toMatchObject({ etag: second.etag })
  })

  it('surfaces 412 as the typed precondition failure and changes nothing', async () => {
    const store = makeStore()
    const { etag } = await store.put(POINTER_KEY, new Uint8Array([1]), { ifNoneMatch: '*' })

    const created = await store.put(POINTER_KEY, new Uint8Array([2]), { ifNoneMatch: '*' }).catch((e) => e)
    expect(created).toBeInstanceOf(PreconditionFailedError)
    expect(created).toMatchObject({ key: POINTER_KEY, status: 412 })

    const replaced = await store.put(POINTER_KEY, new Uint8Array([3]), { ifMatch: '"0000"' }).catch((e) => e)
    expect(replaced).toBeInstanceOf(PreconditionFailedError)
    expect(backend.objects.get(POINTER_KEY)).toEqual({ bytes: new Uint8Array([1]), etag })
  })

  it('refreshes an expired URL once and succeeds', async () => {
    const store = makeStore()
    await store.prepareGets([POINTER_KEY])
    await store.prepare([{ key: SEGMENT(1), op: 'put', contentType: 'application/octet-stream', ifNoneMatch: '*' }])
    backend.expireIssuedUrls()

    expect(await store.get(POINTER_KEY)).toBeNull()
    await store.put(SEGMENT(1), new Uint8Array([9]), { ifNoneMatch: '*' })
    expect(backend.storageCalls.map((c) => [c.method, c.status])).toEqual([
      ['GET', 403],
      ['GET', 404],
      ['PUT', 403],
      ['PUT', 200],
    ])
    // Two warm-up calls, then one fresh URL per expired request.
    expect(backend.routeCalls).toHaveLength(4)
    expect(new Set(backend.storageCalls.map((c) => c.url)).size).toBe(4)
  })

  it('gives up after one refresh when storage keeps answering 403', async () => {
    const store = makeStore()
    backend.denyAll = true
    const err = await store.get(POINTER_KEY).catch((e) => e)
    expect(err).toBeInstanceOf(VaultStorageError)
    expect(err).toMatchObject({ key: POINTER_KEY, op: 'get', status: 403 })
    expect(backend.storageCalls).toHaveLength(2)
    expect(backend.routeCalls).toHaveLength(2)
  })

  it('refuses a response whose ETag is not readable', async () => {
    const store = makeStore()
    backend.exposeEtag = false
    await expect(store.put(SEGMENT(1), new Uint8Array([1]), { ifNoneMatch: '*' })).rejects.toBeInstanceOf(VaultStorageError)
  })

  it('deletes an object', async () => {
    const store = makeStore()
    const key = 'vault/objects/ab/' + 'c'.repeat(32)
    await store.put(key, new Uint8Array([1]))
    await store.delete(key)
    expect(await store.get(key)).toBeNull()
  })
})

describe('account changes', () => {
  it('never sends a request after sign-out', async () => {
    const store = makeStore()
    await store.prepareGets([POINTER_KEY, HEADER_KEY])
    const before = backend.calls
    account = null

    await expect(store.get(POINTER_KEY)).rejects.toBeInstanceOf(AccountChangedError)
    await expect(store.put(SEGMENT(1), new Uint8Array([1]), { ifNoneMatch: '*' })).rejects.toBeInstanceOf(AccountChangedError)
    await expect(store.prepareGets([SEGMENT(2)])).rejects.toBeInstanceOf(AccountChangedError)
    await expect(store.list('vault/')).rejects.toBeInstanceOf(AccountChangedError)
    expect(backend.calls).toBe(before)
    expect(getToken).toHaveBeenCalledTimes(1)

    // The same account signing back in does not revive a closed store.
    account = 'user-a'
    await expect(store.get(POINTER_KEY)).rejects.toBeInstanceOf(AccountChangedError)
    expect(backend.calls).toBe(before)
  })

  it('discards a read that was in flight when another account signed in, and sends nothing after', async () => {
    await backend.load(new Map([[POINTER_KEY, new Uint8Array([1, 2, 3])]]))
    const store = makeStore()
    backend.beforeStorage = () => {
      account = 'user-b'
    }
    await expect(store.get(POINTER_KEY)).rejects.toBeInstanceOf(AccountChangedError)
    const after = backend.calls
    await expect(store.get(POINTER_KEY)).rejects.toBeInstanceOf(AccountChangedError)
    expect(backend.calls).toBe(after)
    expect(store.active).toBe(false)
  })

  it('does not send the storage request when the account changes while the URL is being signed', async () => {
    const store = makeStore()
    getToken.mockImplementationOnce(async () => {
      account = null
      return 'token-1'
    })
    await expect(store.put(SEGMENT(1), new Uint8Array([1]), { ifNoneMatch: '*' })).rejects.toBeInstanceOf(AccountChangedError)
    expect(backend.calls).toBe(0)
  })

  it('dispose aborts requests in flight and fails queued ones', async () => {
    const store = makeStore()
    let release!: () => void
    backend.beforeStorage = () => new Promise<void>((resolve) => (release = resolve))
    const inFlight = store.get(POINTER_KEY)
    await vi.waitFor(() => expect(release).toBeTypeOf('function'))
    const queued = store.get(SEGMENT(1))
    store.dispose()
    release()
    await expect(inFlight).rejects.toBeInstanceOf(AccountChangedError)
    await expect(queued).rejects.toBeInstanceOf(AccountChangedError)
    expect(backend.routeCalls).toHaveLength(1)
  })
})

describe('the codec over signed URLs', () => {
  it('creates a vault, commits, and reads it back without ever listing', async () => {
    const store = makeStore()
    const list = vi.spyOn(store, 'list')
    const dek = await importDek(fromHex(TEST_DEK_HEX))
    const empty = await createVault(store, dek, { createdAtMs: 1_700_000_000_000, keySlots: {} })
    const result = await commit(store, dek, empty, {
      records: [await entryDraft(dek, 'entry-1', 'First')],
      operationId: 'op-00000001',
      deviceId: 'web-test',
      committedAtMs: 1_700_000_000_001,
    })
    expect(result.status).toBe('committed')
    const snapshot = await readVault(store, dek)
    expect(snapshot.revision).toBe(1)
    expect(snapshot.pointerEtag).toBe(backend.objects.get(POINTER_KEY)!.etag)
    expect(list).not.toHaveBeenCalled()
    expect(backend.headerViolations).toEqual([])
  })

  it('turns a lost pointer race into the typed commit conflict', async () => {
    const dek = await importDek(fromHex(TEST_DEK_HEX))
    const first = makeStore()
    const second = makeStore()
    const empty = await createVault(first, dek, { createdAtMs: 1_700_000_000_000, keySlots: {} })
    const base = await readVault(second, dek)
    const input = async (id: string, operationId: string) => ({
      records: [await entryDraft(dek, id, id)],
      operationId,
      deviceId: 'web-test',
      committedAtMs: 1_700_000_000_001,
    })
    const won = await commit(first, dek, empty, await input('entry-a', 'op-0000000a'))
    expect(won.status).toBe('committed')
    const lost = await commit(second, dek, base, await input('entry-b', 'op-0000000b'))
    expect(lost).toMatchObject({
      status: 'conflict',
      conflict: { reason: 'pointer-changed', httpStatus: 412, baseRevision: 0, attemptedRevision: 1 },
    })
    expect((await readVault(second, dek)).state.latest.has('entry-b')).toBe(false)
  })
})

describe('list', () => {
  it('is not available through signed URLs: no route call, a typed error', async () => {
    const store = makeStore()
    const err = await store.list('vault/manifests/').catch((e) => e)
    expect(err).toBeInstanceOf(ListNotSupportedError)
    expect(err.prefix).toBe('vault/manifests/')
    expect(backend.calls).toBe(0)
  })

  it('uses a key source when one is given', async () => {
    const store = makeStore({ listKeys: async () => ['vault/manifests/b', 'vault/segments/x', 'vault/manifests/a'] })
    expect(await store.list('vault/manifests/')).toEqual(['vault/manifests/a', 'vault/manifests/b'])
  })

  it('verifyVault is the one reference function that lists: it reports the chain as unverified, not the vault as broken', async () => {
    await backend.load(await fixtureObjects('main'))
    const dek = await importDek(fromHex(TEST_DEK_HEX))
    const withoutList = await verifyVault(makeStore(), dek)
    expect(withoutList.revision).toBe(5)
    expect(withoutList.chainComplete).toBe(false)
    expect(withoutList.problems.join('\n')).toMatch(/Hash chain: .*not available through signed URLs/)

    const keys = [...backend.objects.keys()]
    const withList = await verifyVault(makeStore({ listKeys: async (prefix) => keys.filter((k) => k.startsWith(prefix)) }), dek)
    expect(withList.problems).toEqual([])
    expect(withList).toMatchObject({ ok: true, chainVerified: 5, chainComplete: true })
  })
})

it('the fake route path is the store default', () => {
  expect(ROUTE).toBe('/api/vault/object-urls')
})
