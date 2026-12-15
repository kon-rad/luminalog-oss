import { vi, describe, it, expect } from 'vitest'

// Static fake credentials: the real presigner runs, nothing is sent.
vi.mock('../config', () => ({
  config: {
    AWS_S3_BUCKET: 'test-bucket',
    AWS_REGION: 'us-east-1',
    AWS_ACCESS_KEY_ID: 'AKIDEXAMPLE',
    AWS_SECRET_ACCESS_KEY: 'not-a-real-secret',
  },
}))
vi.mock('../middleware/firebaseAuth', () => ({
  firebaseAuth: (_req: any, _res: any, next: any) => next(),
}))

import { createVaultObjectUrlsHandler, vaultObjectUrlsHandler, vaultObjectsRouter } from './vaultObjects'

function mockRes() {
  const res: any = { statusCode: 200 }
  res.status = vi.fn((c: number) => { res.statusCode = c; return res })
  res.json = vi.fn((b: any) => { res.body = b; return res })
  return res
}

async function call(handler: any, uid: string, body: unknown) {
  const res = mockRes()
  await handler({ uid, body } as any, res, () => {})
  return res
}

const SEGMENT = 'vault/segments/ab/0123456789abcdef0123456789abcdef'

describe('POST /object-urls', () => {
  it('exposes one POST route', () => {
    const routes = (vaultObjectsRouter as any).stack.filter((l: any) => l.route).map((l: any) => [l.route.path, l.route.methods])
    expect(routes).toEqual([['/object-urls', { post: true }]])
  })

  it('signs the documented request', async () => {
    const res = await call(vaultObjectUrlsHandler, 'u1', {
      storageGeneration: 1,
      objects: [
        { key: SEGMENT, op: 'put', contentType: 'application/octet-stream', ifNoneMatch: '*' },
        { key: 'vault/current', op: 'put', contentType: 'application/json', ifMatch: '"9b2c"' },
        { key: 'vault/current', op: 'get' },
      ],
    })
    expect(res.statusCode).toBe(200)
    const [segment, pointer, read] = res.body.objects
    expect(segment).toMatchObject({
      key: SEGMENT,
      op: 'put',
      method: 'PUT',
      headers: { 'If-None-Match': '*', 'Content-Type': 'application/octet-stream' },
    })
    expect(pointer.headers).toEqual({ 'Content-Type': 'application/json', 'If-Match': '"9b2c"' })
    expect(new URL(pointer.url).searchParams.get('X-Amz-SignedHeaders')).toBe('content-type;host;if-match')
    expect(new URL(pointer.url).pathname).toBe('/users/u1/vault/current')
    expect(read).toMatchObject({ method: 'GET', headers: {} })
    expect(typeof read.expiresAtMs).toBe('number')
  })

  it('takes the owner from the authenticated uid, not from the body', async () => {
    const res = await call(vaultObjectUrlsHandler, 'u1', {
      uid: 'u2',
      root: 'users/u2/',
      objects: [{ key: 'vault/current', op: 'get', uid: 'u2' }],
    })
    expect(res.statusCode).toBe(200)
    expect(new URL(res.body.objects[0].url).pathname).toBe('/users/u1/vault/current')
  })

  it('refuses a key that names another account', async () => {
    for (const key of ['users/u2/vault/current', '../u2/vault/current']) {
      const res = await call(vaultObjectUrlsHandler, 'u1', { objects: [{ key, op: 'get' }] })
      expect(res.statusCode).toBe(400)
      expect(res.body).toMatchObject({ code: 'invalid_key', index: 0 })
      expect(res.body.objects).toBeUndefined()
    }
  })

  it('refuses an unconditional pointer put', async () => {
    const res = await call(vaultObjectUrlsHandler, 'u1', { objects: [{ key: 'vault/current', op: 'put' }] })
    expect(res.statusCode).toBe(400)
    expect(res.body.code).toBe('condition_required')
  })

  it('refuses a delete of a segment', async () => {
    const res = await call(vaultObjectUrlsHandler, 'u1', { objects: [{ key: SEGMENT, op: 'delete' }] })
    expect(res.statusCode).toBe(400)
    expect(res.body.code).toBe('delete_refused')
  })

  it('refuses a missing body, an empty batch and an oversized batch', async () => {
    expect((await call(vaultObjectUrlsHandler, 'u1', undefined)).statusCode).toBe(400)
    expect((await call(vaultObjectUrlsHandler, 'u1', { objects: [] })).statusCode).toBe(400)
    const many = Array(101).fill({ key: 'vault/current', op: 'get' })
    const res = await call(vaultObjectUrlsHandler, 'u1', { objects: many })
    expect(res.statusCode).toBe(400)
    expect(res.body.code).toBe('too_many_objects')
  })

  it.each([[0], [-1], [1.5], ['1']])('refuses the storageGeneration %j', async storageGeneration => {
    const res = await call(vaultObjectUrlsHandler, 'u1', { storageGeneration, objects: [{ key: 'vault/current', op: 'get' }] })
    expect(res.statusCode).toBe(400)
  })

  it('runs the authorize gate before signing and passes its refusal through', async () => {
    const authorize = vi.fn(async (_uid: string, generation: number | undefined) => {
      if (generation !== 2) throw { httpStatus: 409, message: 'Stale storage generation' }
    })
    const handler = createVaultObjectUrlsHandler({ authorize })
    const stale = await call(handler, 'u1', { storageGeneration: 1, objects: [{ key: 'vault/current', op: 'get' }] })
    expect(stale.statusCode).toBe(409)
    expect(stale.body).toEqual({ error: 'Stale storage generation' })
    const current = await call(handler, 'u1', { storageGeneration: 2, objects: [{ key: 'vault/current', op: 'get' }] })
    expect(current.statusCode).toBe(200)
    expect(authorize).toHaveBeenCalledWith('u1', 2, expect.anything())
  })

  it('answers with the structured body and status the authorize gate throws, 5xx included', async () => {
    const request = { storageGeneration: 1, objects: [{ key: 'vault/current', op: 'get' }] }
    const stale = await call(createVaultObjectUrlsHandler({
      authorize: () => { throw { httpStatus: 409, body: { error: 'stale_generation', storageGeneration: 2 } } },
    }), 'u1', request)
    expect(stale.statusCode).toBe(409)
    expect(stale.body).toEqual({ error: 'stale_generation', storageGeneration: 2 })

    const down = await call(createVaultObjectUrlsHandler({
      authorize: () => { throw { httpStatus: 503, body: { error: 'vault_unavailable' } } },
    }), 'u1', request)
    expect(down.statusCode).toBe(503)
    expect(down.body).toEqual({ error: 'vault_unavailable' })

    // Anything without a usable status is still an internal error.
    const errorSpy = vi.spyOn(console, 'error').mockImplementation(() => {})
    const broken = await call(createVaultObjectUrlsHandler({
      authorize: () => { throw new Error('boom') },
    }), 'u1', request)
    expect(broken.statusCode).toBe(500)
    errorSpy.mockRestore()
  })
})
