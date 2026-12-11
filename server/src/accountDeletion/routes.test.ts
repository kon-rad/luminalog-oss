import { describe, expect, it, vi } from 'vitest'
import express from 'express'
import { createServer, type Server } from 'node:http'
import type { AddressInfo } from 'node:net'
import { createDeletionRouter, type AccountDeletionDeps } from './routes'

const NOW = 1_800_000_000_000
async function post(deps: Partial<AccountDeletionDeps>, headers: Record<string, string> = { authorization: 'Bearer t' }, body: unknown = {}) {
  const calls: string[] = []
  const app = express()
  app.use(express.json())
  app.use('/v1/account/deletion', createDeletionRouter({
    verifyToken: async () => ({ uid: 'u1', auth_time: NOW / 1000 - 10 }),
    deleteAuthUser: async () => { calls.push('auth') },
    deleteUserData: async () => { calls.push('data') },
    now: () => NOW,
    ...deps,
  }))
  const server: Server = createServer(app)
  await new Promise<void>(r => server.listen(0, r))
  try {
    const res = await fetch(`http://127.0.0.1:${(server.address() as AddressInfo).port}/v1/account/deletion`, {
      method: 'POST', headers: { 'content-type': 'application/json', ...headers }, body: JSON.stringify(body),
    })
    return { code: res.status, json: await res.json() as any, calls }
  } finally { server.close() }
}

describe('POST /v1/account/deletion', () => {
  it('deletes the Auth user first, then the data, and answers completed', async () => {
    const deleted: string[] = []
    const r = await post({ onAuthDeleted: uid => deleted.push(uid) })
    expect(r.code).toBe(200)
    expect(r.json).toEqual({ status: 'completed' })
    expect(r.calls).toEqual(['auth', 'data'])
    expect(deleted).toEqual(['u1'])
  })

  it('rejects a missing or invalid token without deleting anything', async () => {
    const none = await post({}, {})
    expect(none.code).toBe(401)
    const bad = await post({ verifyToken: async () => { throw new Error('bad') } })
    expect(bad.code).toBe(401)
    expect(none.calls.concat(bad.calls)).toEqual([])
  })

  it('requires a recent sign-in unless a wallet proof is valid', async () => {
    const stale = { verifyToken: async () => ({ uid: 'u1', auth_time: NOW / 1000 - 3600 }) }
    const denied = await post(stale)
    expect(denied.code).toBe(401)
    expect(denied.calls).toEqual([])
    const consumeProof = vi.fn((uid: string, proof: unknown) => uid === 'u1' && proof === 'proof')
    const allowed = await post({ ...stale, consumeProof }, { authorization: 'Bearer t' }, { deletionProof: 'proof' })
    expect(allowed.code).toBe(200)
    expect(allowed.calls).toEqual(['auth', 'data'])
  })

  it('reports 500 when data cleanup fails after the Auth user is gone, and can be retried', async () => {
    let fail = true
    const calls: string[] = []
    const deps = {
      deleteAuthUser: async () => { calls.push('auth') },
      deleteUserData: async () => { calls.push('data'); if (fail) throw new Error('s3 down') },
    }
    const first = await post(deps)
    expect(first.code).toBe(500)
    fail = false
    const second = await post(deps)
    expect(second.code).toBe(200)
    expect(calls).toEqual(['auth', 'data', 'auth', 'data'])
  })

  it('does not touch data when the Auth deletion itself fails', async () => {
    const r = await post({ deleteAuthUser: async () => { throw new Error('auth down') } })
    expect(r.code).toBe(500)
    expect(r.calls).toEqual([])
  })
})
