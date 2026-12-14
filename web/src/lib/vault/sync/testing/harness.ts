// TEST SUPPORT ONLY. One vault in memory, one in-memory catalog, and any
// number of simulated devices that share them. Each device has its own
// IndexedDB database (its own browser profile) and its own fault-injecting
// view of storage.

import { MemoryObjectStore, createVault, importDek, open, type EntryRecord } from '@argo/vault'
import { VaultSession, type EntrySearchIndex } from '../../repo/session'
import { PendingOperationStore } from '../pendingStore'
import { FakeCatalog } from './fakeCatalog'
import { FaultStore } from './faultStore'

export const TEST_VAULT_ID = '0f6c9a0e-8f7b-4b6a-9e0c-1d2f3a4b5c6d'

let serial = 0

export interface TestWorld {
  uid: string
  vaultId: string
  dek: CryptoKey
  storage: MemoryObjectStore
  catalog: FakeCatalog
  /** The clock every device of this world uses. Replace it to control timestamps. */
  clock: () => number
  /** Set before `device()` to give its session a search index. Default: none. */
  searchIndex?: EntrySearchIndex
  /** A new session for a device. Calling it again with the same name is a reload of that device. */
  device(name: string, dbName?: string): TestDevice
}

export interface TestDevice {
  name: string
  store: FaultStore
  session: VaultSession
}

export async function testDek(seed = 7): Promise<CryptoKey> {
  return importDek(new Uint8Array(32).fill(seed))
}

/** A fresh vault account. `uid` and the storage are unique per call, so tests do not share state. */
export async function createWorld(options: { uid?: string; catalog?: FakeCatalog; seed?: number } = {}): Promise<TestWorld> {
  const run = ++serial
  const uid = options.uid ?? `user-${run}`
  const dek = await testDek(options.seed ?? 7)
  const storage = new MemoryObjectStore()
  const vaultId = TEST_VAULT_ID.slice(0, -4) + String(run).padStart(4, '0')
  await createVault(storage, dek, { vaultId, createdAtMs: 1_765_000_000_000, keySlots: {} })
  const catalog = options.catalog ?? new FakeCatalog()
  catalog.addVaultAccount(uid, vaultId)
  let clock = 1_765_800_000_000
  const world: TestWorld = {
    clock: () => (clock += 1000),
    uid,
    vaultId,
    dek,
    storage,
    catalog,
    device(name: string, dbName?: string): TestDevice {
      const store = new FaultStore(storage)
      const account = catalog.user(uid).account
      const session = new VaultSession({
        uid,
        account,
        store,
        catalog: catalog.api(uid, `device-${name}`),
        pending: new PendingOperationStore(uid, dbName ?? `sync-test-${run}-${name}`),
        dek: () => dek,
        deviceId: `device-${name}`,
        now: () => world.clock(),
        // Tests step through a commit themselves.
        autoDrain: false,
        searchIndex: world.searchIndex,
      })
      return { name, store, session }
    },
  }
  return world
}

/** The decrypted title and content of an entry record. */
export async function plain(dek: CryptoKey, record: unknown): Promise<{ title: string; content: string }> {
  const entry = record as EntryRecord
  return { title: await open(dek, entry.fields.title!), content: await open(dek, entry.fields.content!) }
}
