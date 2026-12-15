import { describe, expect, it, vi } from 'vitest'
import { AccountChangedError } from '../storage/objectUrls'
import {
  CatalogClient,
  CatalogError,
  CatalogNetworkError,
  ClientUpdateRequiredError,
  PredecessorMismatchError,
  StaleGenerationError,
  VaultUnavailableError,
  WritesPausedError,
} from './catalogClient'

function client(fetchImpl: typeof fetch, overrides: { current?: () => string | null; token?: (force: boolean) => Promise<string> } = {}) {
  return new CatalogClient({
    account: 'alice',
    currentAccount: overrides.current ?? (() => 'alice'),
    getToken: overrides.token ?? (async (force) => (force ? 'fresh' : 'cached')),
    deviceId: 'web-device-1',
    fetch: fetchImpl,
  })
}

const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status })

const commit = {
  operationId: '7b1d6c1e-0000-4000-8000-000000000001',
  storageGeneration: 1,
  expectedPredecessor: 41,
  revision: 42,
  manifestKey: 'vault/manifests/000000000042-7b1d6c1e-0000-4000-8000-000000000001',
  manifestSha256: 'ab'.repeat(32),
  delta: [],
}

describe('catalog client', () => {
  it('reads both account shapes', async () => {
    const fetchImpl = vi
      .fn()
      .mockResolvedValueOnce(json({ backend: 'firestore', migrationState: 'none' }))
      .mockResolvedValueOnce(
        json({
          backend: 'vault',
          migrationState: 'switched',
          storageGeneration: 1,
          storageKind: 'argo_s3',
          vaultId: 'v-1',
          headRevision: 42,
          headManifestSha256: 'cd'.repeat(32),
          writesPaused: false,
          minFormatVersion: 1,
          root: 'users/alice/',
        }),
      )
    const c = client(fetchImpl as never)
    expect(await c.getAccount()).toEqual({ backend: 'firestore', migrationState: 'none' })
    expect(await c.getAccount()).toMatchObject({ backend: 'vault', vaultId: 'v-1', headRevision: 42, writesPaused: false })
    const [url, init] = fetchImpl.mock.calls[0]!
    expect(url).toBe('/api/vault/account')
    expect(init.headers).toEqual({ authorization: 'Bearer cached' })
  })

  it('sends the format version and the device ID with a commit', async () => {
    const fetchImpl = vi.fn().mockResolvedValue(json({ committed: true, revision: 42, cursor: 42, replayed: false }))
    expect(await client(fetchImpl as never).commitRevision(commit)).toEqual({
      committed: true,
      revision: 42,
      cursor: 42,
      replayed: false,
    })
    const [url, init] = fetchImpl.mock.calls[0]!
    expect(url).toBe('/api/vault/revisions')
    expect(init.method).toBe('POST')
    expect(init.headers).toEqual({
      authorization: 'Bearer cached',
      'content-type': 'application/json',
      'x-argo-vault-format': '1',
      'x-argo-device-id': 'web-device-1',
    })
    expect(JSON.parse(init.body)).toEqual(commit)
  })

  it('maps every documented refusal to its own error', async () => {
    const cases: [number, Record<string, unknown>, (e: unknown) => void][] = [
      [409, { error: 'predecessor_mismatch', headRevision: 44 }, (e) => {
        expect(e).toBeInstanceOf(PredecessorMismatchError)
        expect((e as PredecessorMismatchError).headRevision).toBe(44)
      }],
      [409, { error: 'stale_generation', storageGeneration: 2 }, (e) => {
        expect(e).toBeInstanceOf(StaleGenerationError)
        expect((e as StaleGenerationError).storageGeneration).toBe(2)
      }],
      [423, { error: 'writes_paused' }, (e) => expect(e).toBeInstanceOf(WritesPausedError)],
      [426, { error: 'client_update_required', minFormatVersion: 2 }, (e) => {
        expect(e).toBeInstanceOf(ClientUpdateRequiredError)
        expect((e as ClientUpdateRequiredError).minFormatVersion).toBe(2)
      }],
      [503, { error: 'vault_unavailable' }, (e) => expect(e).toBeInstanceOf(VaultUnavailableError)],
      [502, { error: 'upstream_unreachable' }, (e) => expect(e).toBeInstanceOf(VaultUnavailableError)],
      [400, { error: 'invalid_request' }, (e) => {
        expect(e).toBeInstanceOf(CatalogError)
        expect((e as CatalogError).code).toBe('invalid_request')
      }],
    ]
    for (const [status, body, check] of cases) {
      const fetchImpl = vi.fn().mockResolvedValue(json(body, status))
      const error = await client(fetchImpl as never).commitRevision(commit).catch((e: unknown) => e)
      check(error)
    }
  })

  it('reports a request that got no answer as a network error', async () => {
    const fetchImpl = vi.fn().mockRejectedValue(new TypeError('fetch failed'))
    await expect(client(fetchImpl as never).getAccount()).rejects.toBeInstanceOf(CatalogNetworkError)
  })

  it('retries once with a fresh token after a 401', async () => {
    const fetchImpl = vi
      .fn()
      .mockResolvedValueOnce(json({ error: 'unauthenticated' }, 401))
      .mockResolvedValueOnce(json({ refs: [], next: null, headRevision: 3 }))
    const page = await client(fetchImpl as never).timeline('entry', '1765.a b')
    expect(page).toEqual({ refs: [], next: null, headRevision: 3 })
    expect(fetchImpl.mock.calls[1]![1].headers.authorization).toBe('Bearer fresh')
    expect(fetchImpl.mock.calls[0]![0]).toBe('/api/vault/timeline?type=entry&limit=20&before=1765.a+b')
  })

  it('asks for items in groups of at most 100 unique IDs', async () => {
    const fetchImpl = vi.fn().mockImplementation(async () => json({ refs: [] }))
    const ids = Array.from({ length: 230 }, (_, i) => `id-${i}`)
    await client(fetchImpl as never).items([...ids, 'id-0'])
    expect(fetchImpl).toHaveBeenCalledTimes(3)
    const sizes = fetchImpl.mock.calls.map((c) => new URL(c[0], 'http://localhost').searchParams.get('ids')!.split(',').length)
    expect(sizes).toEqual([100, 100, 30])
  })

  it('sends nothing once another account is signed in', async () => {
    const fetchImpl = vi.fn()
    const c = client(fetchImpl as never, { current: () => 'bob' })
    await expect(c.getAccount()).rejects.toBeInstanceOf(AccountChangedError)
    await expect(c.commitRevision(commit)).rejects.toBeInstanceOf(AccountChangedError)
    expect(fetchImpl).not.toHaveBeenCalled()
  })

  it('discards an answer that arrives after the account changed', async () => {
    let who = 'alice'
    const fetchImpl = vi.fn().mockImplementation(async () => {
      who = 'bob'
      return json({ refs: [{ itemId: 'private', revision: 1, createdAtMs: 1, segmentKey: 'vault/segments/aa/x' }], next: null, headRevision: 1 })
    })
    const c = client(fetchImpl as never, { current: () => who })
    await expect(c.timeline('entry')).rejects.toBeInstanceOf(AccountChangedError)
  })

  it('refuses a malformed answer instead of passing it on', async () => {
    const fetchImpl = vi.fn().mockResolvedValue(json({ backend: 'vault' }))
    await expect(client(fetchImpl as never).getAccount()).rejects.toMatchObject({ code: 'malformed_response' })
  })
})
