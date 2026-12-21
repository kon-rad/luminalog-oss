// entryEmotion for an account on the vault. The Firestore behaviour is covered,
// unchanged, by entryEmotion.test.ts.
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

vi.mock('../featureFlags', () => ({ EMOTION_DETECTION_ENABLED: true }))

const scoreText = vi.fn()
vi.mock('./humeService', () => ({
  scoreText: (...a: any[]) => scoreText(...a),
  scoreAudio: vi.fn(),
  topN: () => [],
}))
const firestore = vi.hoisted(() => ({ collection: vi.fn(), runTransaction: vi.fn() }))
vi.mock('../middleware/firebaseAuth', () => ({ db: firestore }))

import { scoreEntryEmotion } from './entryEmotion'
import { _setVaultCatalogForTests } from './vault/accountBackend'
import { MemoryCatalogStore } from './vault/catalogStore.memory'
import { unreachableCatalog, vaultStoreWith } from './vault/vaultFixture'

const args = (uid: string) => ({
  uid, journalId: 'j1', content: 'I feel great', data: { userId: uid }, downloadAudio: async (): Promise<null> => null,
})

beforeEach(() => {
  vi.clearAllMocks()
  scoreText.mockResolvedValue({ scores: { Joy: 0.8 } })
  vi.spyOn(console, 'error').mockImplementation(() => undefined)
})
afterEach(() => {
  _setVaultCatalogForTests()
  vi.restoreAllMocks()
})

describe('scoreEntryEmotion and the account backend', () => {
  it('vault account: scores nothing and writes nothing to Firestore', async () => {
    const store = await vaultStoreWith('alice')
    _setVaultCatalogForTests(() => store)
    await scoreEntryEmotion(args('alice'))
    expect(scoreText).not.toHaveBeenCalled()
    expect(firestore.collection).not.toHaveBeenCalled()
    expect(firestore.runTransaction).not.toHaveBeenCalled()
  })

  it('catalog unreachable: no write and no throw', async () => {
    _setVaultCatalogForTests(() => unreachableCatalog().store)
    await expect(scoreEntryEmotion(args('alice'))).resolves.toBeUndefined()
    expect(scoreText).not.toHaveBeenCalled()
    expect(firestore.runTransaction).not.toHaveBeenCalled()
  })

  it('Firestore account in a deployment with a catalog: still writes through the transaction', async () => {
    _setVaultCatalogForTests(() => new MemoryCatalogStore())
    firestore.collection.mockReturnValue({ doc: () => ({ collection: () => ({ doc: () => ({}) }) }) })
    await scoreEntryEmotion(args('bob'))
    expect(scoreText).toHaveBeenCalled()
    expect(firestore.runTransaction).toHaveBeenCalledTimes(1)
  })
})
