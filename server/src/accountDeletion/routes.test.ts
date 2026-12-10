import express from 'express'
import type { Server } from 'node:http'
import { afterAll, beforeAll, describe, expect, it } from 'vitest'
import { createDeletionRouter } from './routes'
import type { DeletionJob, DeletionStore } from './job'

const jobs = new Map<string, DeletionJob>()
const store: DeletionStore = {
  async get(uid) { return jobs.get(uid) ?? null },
  async start(uid, nowMs) {
    const job: DeletionJob = jobs.get(uid) ?? { uid, state: 'pending', step: 0, requestedAtMs: nowMs, nextAttemptMs: nowMs, attempts: 0 }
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
    expect((await call('POST', 'alice')).status).toBe(202)
    expect(await (await call('POST', 'alice')).json()).toEqual({ status: 'pending' })
    expect(jobs.size).toBe(1)
    expect((await call('GET', 'bob')).status).toBe(404)
    expect(await (await call('GET', 'alice')).json()).toEqual({ status: 'pending' })
  })
})
