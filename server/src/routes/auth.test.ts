import { vi, describe, it, expect, beforeEach } from 'vitest'

// In-memory Firestore stand-in supporting doc().get()/set({merge}) and
// collection().where(field, '==', value).limit(n).get(), mirroring the style
// established in keys.test.ts and nft.test.ts.
const { store, db, markers } = vi.hoisted(() => {
  const markers = new Set<string>()
  const store = new Map<string, Record<string, any>>()
  function makeDocRef(id: string) {
    return {
      id,
      async set(data: Record<string, any>, opts?: { merge?: boolean }) {
        const existing = opts?.merge ? store.get(id) ?? {} : {}
        store.set(id, { ...existing, ...data })
      },
      async get() {
        const d = store.get(id)
        return { exists: !!d, id, data: () => d, get: (field: string) => d?.[field] }
      },
    }
  }
  const db = {
    collection: (_name: string) => ({
      doc: (id: string) => _name === 'accountDeletionMarkers' ? { get: async () => ({ exists: markers.has(id) }) } : makeDocRef(id),
      where: (field: string, _op: string, value: unknown) => ({
        limit: (_n: number) => ({
          async get() {
            const matches = [...store.entries()]
              .filter(([, data]) => data[field] === value)
              .map(([id, data]) => ({ id, data: () => data }))
            return { empty: matches.length === 0, docs: matches }
          },
        }),
      }),
    }),
  }
  ;(db as any).runTransaction = async (fn: any) => fn({ get: (ref: any) => ref.get(), set: (ref: any, data: any, opts: any) => ref.set(data, opts) })
  return { store, db, markers }
})

vi.mock('../middleware/firebaseAuth', () => ({
  firebaseAuth: (req: any, _res: any, next: any) => { req.uid = 'caller-uid'; next() },
  db,
}))

const authMock = vi.hoisted(() => ({
  createUser: vi.fn(async () => ({ uid: 'new-uid' })),
  createCustomToken: vi.fn(async (uid: string) => `token-for-${uid}`),
  getUser: vi.fn(async (uid: string) => ({ uid, customClaims: undefined })),
  setCustomUserClaims: vi.fn(async () => undefined),
}))
vi.mock('firebase-admin', () => ({
  default: { auth: () => authMock },
}))

let parseResult: any = null
const verifyMessageMock = vi.fn(async () => true)
vi.mock('viem', () => ({
  createPublicClient: () => ({ verifyMessage: verifyMessageMock }),
  http: () => ({}),
}))
vi.mock('viem/chains', () => ({ mainnet: { id: 1 } }))
let nonceCounter = 0
vi.mock('viem/siwe', () => ({
  generateSiweNonce: () => `nonce-${nonceCounter++}`,
  parseSiweMessage: (_message: string) => parseResult,
}))

import { authRouter, nonceHandler, verifyHandler, linkHandler, reauthenticateForDeletionHandler, issueNonce, consumeNonce } from './auth'

function mockRes() {
  const res: any = { statusCode: 200 }
  res.status = (c: number) => { res.statusCode = c; return res }
  res.json = (b: any) => { res.body = b; return res }
  return res
}

const FIXED_ADDRESS = '0xAbC1230000000000000000000000000000000f'
const FIXED_ADDRESS_LOWER = '0xabc1230000000000000000000000000000000f'

beforeEach(() => {
  store.clear()
  markers.clear()
  nonceCounter = 0
  parseResult = { address: FIXED_ADDRESS, nonce: '', chainId: 1, domain: 'myargoquest.com' }
  verifyMessageMock.mockReset()
  verifyMessageMock.mockResolvedValue(true)
  authMock.createUser.mockReset().mockResolvedValue({ uid: 'new-uid' })
  authMock.createCustomToken.mockReset().mockImplementation(async (uid: string) => `token-for-${uid}`)
  authMock.getUser.mockReset().mockResolvedValue({ uid: 'caller-uid', customClaims: undefined })
  authMock.setCustomUserClaims.mockReset().mockResolvedValue(undefined)
})

describe('GET /v1/auth/siwe/nonce', () => {
  it('issues a distinct nonce on each call', async () => {
    const res1 = mockRes()
    await nonceHandler({} as any, res1)
    const res2 = mockRes()
    await nonceHandler({} as any, res2)
    expect(res1.body.nonce).not.toBe(res2.body.nonce)
  })
})

describe('nonce consumption', () => {
  it('consumes a nonce exactly once', () => {
    const nonce = issueNonce()
    expect(consumeNonce(nonce)).toBe(true)
    expect(consumeNonce(nonce)).toBe(false)
  })

  it('rejects a nonce that was never issued', () => {
    expect(consumeNonce('never-issued')).toBe(false)
  })
})

describe('POST /v1/auth/siwe/verify', () => {
  it('creates a new uid and returns a custom token when the wallet is unseen', async () => {
    const nonce = issueNonce()
    parseResult = { address: FIXED_ADDRESS, nonce, chainId: 1, domain: 'myargoquest.com' }
    const req: any = { body: { message: 'siwe-message', signature: '0xsig' } }
    const res = mockRes()
    await verifyHandler(req, res)
    expect(res.statusCode).toBe(200)
    expect(res.body.firebaseCustomToken).toBe('token-for-new-uid')
    expect(store.get('new-uid')?.walletAddress).toBe(FIXED_ADDRESS_LOWER)
    expect(authMock.setCustomUserClaims).toHaveBeenCalledWith('new-uid', { walletAddress: FIXED_ADDRESS_LOWER })
  })

  it('resolves the existing uid for a wallet already linked (does not create a second account)', async () => {
    store.set('existing-uid', { walletAddress: FIXED_ADDRESS_LOWER })
    const nonce = issueNonce()
    parseResult = { address: FIXED_ADDRESS, nonce, chainId: 1, domain: 'myargoquest.com' }
    const req: any = { body: { message: 'siwe-message', signature: '0xsig' } }
    const res = mockRes()
    await verifyHandler(req, res)
    expect(res.body.firebaseCustomToken).toBe('token-for-existing-uid')
    expect(authMock.createUser).not.toHaveBeenCalled()
  })

  it('does not return a token if deletion starts while the token is minted', async () => {
    store.set('existing-uid', { walletAddress: FIXED_ADDRESS_LOWER })
    authMock.createCustomToken.mockImplementationOnce(async () => {
      markers.add('existing-uid')
      return 'do-not-return'
    })
    const nonce = issueNonce()
    parseResult = { address: FIXED_ADDRESS, nonce, chainId: 1, domain: 'myargoquest.com' }
    const res = mockRes()
    await verifyHandler({ body: { message: 'siwe-message', signature: '0xsig' } } as any, res)
    expect(res.statusCode).toBe(403)
    expect(res.body.firebaseCustomToken).toBeUndefined()
  })

  it('401s on an invalid signature', async () => {
    verifyMessageMock.mockResolvedValue(false)
    const nonce = issueNonce()
    parseResult = { address: FIXED_ADDRESS, nonce, chainId: 1, domain: 'myargoquest.com' }
    const req: any = { body: { message: 'siwe-message', signature: '0xsig' } }
    const res = mockRes()
    await verifyHandler(req, res)
    expect(res.statusCode).toBe(401)
  })

  it('401s on a replayed (already-consumed) nonce', async () => {
    const nonce = issueNonce()
    parseResult = { address: FIXED_ADDRESS, nonce, chainId: 1, domain: 'myargoquest.com' }
    consumeNonce(nonce)
    const req: any = { body: { message: 'siwe-message', signature: '0xsig' } }
    const res = mockRes()
    await verifyHandler(req, res)
    expect(res.statusCode).toBe(401)
  })

  it('400s on a missing message', async () => {
    const req: any = { body: { signature: '0xsig' } }
    const res = mockRes()
    await verifyHandler(req, res)
    expect(res.statusCode).toBe(400)
  })

  it('400s when the SIWE message domain is not on the allowlist (relay-attack guard)', async () => {
    const nonce = issueNonce()
    parseResult = { address: FIXED_ADDRESS, nonce, chainId: 1, domain: 'evil.example' }
    const req: any = { body: { message: 'siwe-message', signature: '0xsig' } }
    const res = mockRes()
    await verifyHandler(req, res)
    expect(res.statusCode).toBe(400)
    expect(verifyMessageMock).not.toHaveBeenCalled()
  })
})

describe('POST /v1/auth/siwe/link (authenticated)', () => {
  it('does not link a wallet after deletion begins', async () => {
    markers.add('caller-uid')
    const nonce = issueNonce()
    parseResult = { address: FIXED_ADDRESS, nonce, chainId: 1, domain: 'myargoquest.com' }
    const res = mockRes()
    await linkHandler({ uid: 'caller-uid', body: { message: 'siwe-message', signature: '0xsig' } } as any, res)
    expect(res.statusCode).toBe(403)
    expect(store.has('caller-uid')).toBe(false)
  })

  it('links a fresh wallet to the caller uid', async () => {
    const nonce = issueNonce()
    parseResult = { address: FIXED_ADDRESS, nonce, chainId: 1, domain: 'myargoquest.com' }
    const req: any = { uid: 'caller-uid', body: { message: 'siwe-message', signature: '0xsig' } }
    const res = mockRes()
    await linkHandler(req, res)
    expect(res.statusCode).toBe(200)
    expect(res.body.walletAddress).toBe(FIXED_ADDRESS_LOWER)
    expect(store.get('caller-uid')?.walletAddress).toBe(FIXED_ADDRESS_LOWER)
  })

  it('409s when the wallet is already linked to a different uid', async () => {
    store.set('someone-else', { walletAddress: FIXED_ADDRESS_LOWER })
    const nonce = issueNonce()
    parseResult = { address: FIXED_ADDRESS, nonce, chainId: 1, domain: 'myargoquest.com' }
    const req: any = { uid: 'caller-uid', body: { message: 'siwe-message', signature: '0xsig' } }
    const res = mockRes()
    await linkHandler(req, res)
    expect(res.statusCode).toBe(409)
    expect(store.get('caller-uid')?.walletAddress).toBeUndefined()
  })

  it('is idempotent when the caller re-links their own already-linked wallet', async () => {
    store.set('caller-uid', { walletAddress: FIXED_ADDRESS_LOWER })
    const nonce = issueNonce()
    parseResult = { address: FIXED_ADDRESS, nonce, chainId: 1, domain: 'myargoquest.com' }
    const req: any = { uid: 'caller-uid', body: { message: 'siwe-message', signature: '0xsig' } }
    const res = mockRes()
    await linkHandler(req, res)
    expect(res.statusCode).toBe(200)
  })
})

describe('wallet reauthentication for account deletion', () => {
  it('issues a one-use proof for the existing authenticated wallet only', async () => {
    store.set('caller-uid', { walletAddress: FIXED_ADDRESS_LOWER })
    const nonce = issueNonce()
    parseResult = { address: FIXED_ADDRESS, nonce, chainId: 1, domain: 'myargoquest.com' }
    const res = mockRes()
    await reauthenticateForDeletionHandler({ uid: 'caller-uid', body: { message: 'siwe-message', signature: '0xsig' } } as any, res)
    expect(res.statusCode).toBe(200)
    expect(res.body.deletionProof).toMatch(/^[0-9a-f]{64}$/)
    expect(authMock.createUser).not.toHaveBeenCalled()
    expect(authMock.createCustomToken).not.toHaveBeenCalled()
  })
  it('rejects a different wallet without minting a proof', async () => {
    store.set('caller-uid', { walletAddress: '0x1111111111111111111111111111111111111111' })
    const nonce = issueNonce()
    parseResult = { address: FIXED_ADDRESS, nonce, chainId: 1, domain: 'myargoquest.com' }
    const res = mockRes()
    await reauthenticateForDeletionHandler({ uid: 'caller-uid', body: { message: 'siwe-message', signature: '0xsig' } } as any, res)
    expect(res.statusCode).toBe(403)
    expect(res.body.deletionProof).toBeUndefined()
  })
})

describe('router wiring', () => {
  it('requires firebaseAuth only on /siwe/link', () => {
    const layerFor = (path: string) => (authRouter as any).stack.find((l: any) => l.route?.path === path)
    const namesFor = (path: string) => layerFor(path).route.stack.map((h: any) => h.name)
    expect(namesFor('/siwe/nonce')).toEqual(['nonceHandler'])
    expect(namesFor('/siwe/verify')).toEqual(['verifyHandler'])
    expect(namesFor('/siwe/link')).toEqual(['firebaseAuth', 'linkHandler'])
    expect(namesFor('/siwe/reauth')).toEqual(['firebaseAuth', 'reauthenticateForDeletionHandler'])
  })
})
