import express from 'express'
import type { Server } from 'node:http'
import { afterAll, beforeAll, describe, expect, it } from 'vitest'
import { createDeletionRouter } from './routes'
import type { DeletionJob, DeletionStore } from './job'

const jobs = new Map<string, DeletionJob>()
const receipts = new Map<string, string>()
const store: DeletionStore = {
  async get(uid) { return jobs.get(uid) ?? null },
  async getByReceipt(hash) { return jobs.get(receipts.get(hash) ?? '') ?? null },
  async start(uid, nowMs, receiptHash) {
    const job: DeletionJob = jobs.get(uid) ?? { uid, state: 'pending', step: 0, requestedAtMs: nowMs, nextAttemptMs: nowMs, attempts: 0 }
    receipts.set(receiptHash, uid)
    jobs.set(uid, job); return job
  },
  async claim() { return null }, async updateClaimed() { return false },
}
const clock = 2_000_000
const verify = async (token: string) => {
  if (token === 'invalid') throw new Error('invalid')
  if (token === 'stale') return { uid: 'alice', auth_time: 1 }
  return { uid: token, auth_time: Math.floor(clock / 1000) }
}
let server: Server, base: string
beforeAll(async () => {
  const app = express()
  app.use('/v1/account/deletion', createDeletionRouter(store, verify, () => clock))
  server = await new Promise(resolve => { const instance = app.listen(0, '127.0.0.1', () => resolve(instance)) })
  base = `http://127.0.0.1:${(server.address() as {port: number}).port}/v1/account/deletion`
})
afterAll(async () => new Promise<void>((resolve, reject) => server.close(error => error ? reject(error) : resolve())))
const call = (method: string, token?: string) => fetch(base, { method, headers: token ? { Authorization: `Bearer ${token}` } : {} })
describe('account deletion request contract (not mounted)', () => {
  it('requires valid and recent authentication to start', async () => {
    expect((await call('POST')).status).toBe(401)
    expect((await call('POST', 'invalid')).status).toBe(401)
    expect((await call('POST', 'stale')).status).toBe(401)
    expect(jobs.size).toBe(0)
  })
  it('starts one job for the token owner and exposes no other user status', async () => {
    const first = await (await call('POST', 'alice')).json() as { status: string; receipt: string }
    const second = await (await call('POST', 'alice')).json() as { status: string; receipt: string }
    expect(second.status).toBe('pending')
    expect(second.receipt).toMatch(/^[A-Za-z0-9_-]{43}$/)
    expect(second.receipt).not.toBe(first.receipt)
    expect(jobs.size).toBe(1)
    expect((await call('GET', 'bob')).status).toBe(404)
    expect(await (await call('GET', 'alice')).json()).toEqual({ status: 'pending' })
    const status = (receipt: string) => fetch(base, { headers: { 'X-Deletion-Receipt': receipt } })
    expect(await (await status(first.receipt)).json()).toEqual({ status: 'pending' })
    expect(await (await status(second.receipt)).json()).toEqual({ status: 'pending' })
    expect((await status('bad')).status).toBe(404)
    expect(JSON.stringify(jobs.get('alice'))).not.toContain(second.receipt)
  })
})

describe('wallet deletion reauthentication', () => {
  it('accepts a one-time proof bound to the token owner when auth_time is stale', async () => {
    let unused = true
    const consume = (uid: string, proof: unknown) => {
      if (uid !== 'wallet-user' || proof !== 'synthetic-proof' || !unused) return false
      unused = false
      return true
    }
    const app = express().use(express.json()).use('/deletion', createDeletionRouter(store, async () => ({ uid: 'wallet-user', auth_time: 1 }), () => clock, consume))
    const instance: Server = await new Promise(resolve => { const listening = app.listen(0, '127.0.0.1', () => resolve(listening)) })
    try {
      const url = `http://127.0.0.1:${(instance.address() as {port:number}).port}/deletion`
      const post = () => fetch(url, { method: 'POST', headers: { Authorization: 'Bearer synthetic', 'Content-Type': 'application/json' }, body: JSON.stringify({ deletionProof: 'synthetic-proof' }) })
      expect((await post()).status).toBe(202)
      expect((await post()).status).toBe(401)
    } finally { await new Promise<void>((resolve, reject) => instance.close(error => error ? reject(error) : resolve())) }
  })
})

describe('configuration outage', () => {
  it('does not start a job but retains status access for existing receipts', async () => {
    const { createHash } = await import('node:crypto')
    const existingReceipt = 'a'.repeat(43)
    const existingHash = createHash('sha256').update(existingReceipt).digest('hex')
    const job: DeletionJob = { uid: 'existing', state: 'pending', step: 0, requestedAtMs: clock, nextAttemptMs: clock, attempts: 0 }
    jobs.set('existing', job)
    receipts.set(existingHash, 'existing')
    const app = express().use('/deletion', createDeletionRouter(store, verify, () => clock, () => false, () => false))
    const instance: Server = await new Promise(resolve => { const listening = app.listen(0, '127.0.0.1', () => resolve(listening)) })
    try {
      const url = `http://127.0.0.1:${(instance.address() as {port: number}).port}/deletion`
      const post = await fetch(url, { method: 'POST', headers: { Authorization: 'Bearer new-user' } })
      expect(post.status).toBe(503)
      expect(jobs.has('new-user')).toBe(false)
      const status = await fetch(url, { headers: { 'X-Deletion-Receipt': existingReceipt } })
      expect(status.status).toBe(200)
      expect(await status.json()).toEqual({ status: 'pending' })
    } finally { await new Promise<void>((resolve, reject) => instance.close(error => error ? reject(error) : resolve())) }
  })
})

describe('provider preflight', () => {
  it('does not create a marker or job when a required store is unavailable', async () => {
    const app = express().use('/deletion', createDeletionRouter(store, verify, () => clock, () => false, () => true, async () => { throw new Error('store unavailable') }))
    const instance: Server = await new Promise(resolve => { const listening = app.listen(0, '127.0.0.1', () => resolve(listening)) })
    try {
      const url = `http://127.0.0.1:${(instance.address() as {port: number}).port}/deletion`
      const response = await fetch(url, { method: 'POST', headers: { Authorization: 'Bearer preflight-user' } })
      expect(response.status).toBe(503)
      expect(jobs.has('preflight-user')).toBe(false)
    } finally { await new Promise<void>((resolve, reject) => instance.close(error => error ? reject(error) : resolve())) }
  })
})
