import express from 'express'
import { createHash } from 'node:crypto'
import type { Server } from 'node:http'
import { describe, expect, it } from 'vitest'
import { createDeletionRouter } from './routes'
import { createDeletionScheduler } from './scheduler'
import { UPLOAD_WINDOW_MS, type DeletionActions, type DeletionJob, type DeletionStore } from './job'

describe('account deletion request and worker', () => {
  it('starts from a recent-auth request, drains stores, and exposes status after identity deletion', async () => {
    let now = 1_000_000
    const jobs = new Map<string, DeletionJob>(), receipts = new Map<string, string>()
    const data = new Map([['owner', ['journal', 'memory', 'media', 'vector']], ['other', ['journal']]])
    let identityExists = true
    const store: DeletionStore = {
      async get(uid) { return jobs.get(uid) ?? null },
      async getByReceipt(hash) { return jobs.get(receipts.get(hash) ?? '') ?? null },
      async start(uid, start, hash) {
        const job = jobs.get(uid) ?? { uid, state: 'pending', step: 0, requestedAtMs: start, nextAttemptMs: start, attempts: 0 }
        jobs.set(uid, job); receipts.set(hash, uid); return job
      },
      async claim(uid, leaseId, time, leaseMs) {
        const job = jobs.get(uid)
        if (!job || job.state === 'completed' || job.nextAttemptMs > time || (job.leaseUntilMs ?? 0) > time) return null
        const claimed: DeletionJob = { ...job, state: 'running', leaseId, leaseUntilMs: time + leaseMs }
        jobs.set(uid, claimed); return claimed
      },
      async updateClaimed(uid, leaseId, changes) {
        const job = jobs.get(uid)
        if (!job || job.leaseId !== leaseId) return false
        jobs.set(uid, { ...job, ...changes }); return true
      },
    }
    const actions: DeletionActions = {
      async mark_revenuecat() {},
      async delete_firestore(uid) { data.set(uid, (data.get(uid) ?? []).filter(x => !['journal', 'memory'].includes(x))) },
      async delete_vectors(uid) { data.set(uid, (data.get(uid) ?? []).filter(x => x !== 'vector')) },
      async delete_media(uid) { data.set(uid, (data.get(uid) ?? []).filter(x => x !== 'media')) },
      async final_media_sweep(uid) { expect(data.get(uid)).not.toContain('media') },
      async verify_stores(uid) { expect(data.get(uid)).toEqual([]) },
      async delete_auth() { identityExists = false },
    }
    const app = express().use(express.json()).use('/deletion', createDeletionRouter(store, async token => {
      if (!identityExists || token !== 'owner-token') throw new Error('unauthorized')
      return { uid: 'owner', auth_time: Math.floor(now / 1000) }
    }, () => now))
    const server: Server = await new Promise(resolve => { const s = app.listen(0, '127.0.0.1', () => resolve(s)) })
    try {
      const base = `http://127.0.0.1:${(server.address() as { port: number }).port}/deletion`
      const result = await fetch(base, { method: 'POST', headers: { Authorization: 'Bearer owner-token' } })
      expect(result.status).toBe(202)
      const body = await result.json() as { receipt: string }
      expect(receipts.has(createHash('sha256').update(body.receipt).digest('hex'))).toBe(true)
      const scheduler = createDeletionScheduler(store, actions, async time => Array.from(jobs.values()).filter(job => job.nextAttemptMs <= time).map(job => job.uid), () => now)
      for (let i = 0; i < 5; i++) await scheduler.runOnce()
      expect(identityExists).toBe(true)
      now += UPLOAD_WINDOW_MS
      for (let i = 0; i < 4; i++) await scheduler.runOnce()
      expect(identityExists).toBe(false)
      expect(data.get('owner')).toEqual([])
      expect(data.get('other')).toEqual(['journal'])
      const status = await fetch(base, { headers: { 'X-Deletion-Receipt': body.receipt } })
      expect(await status.json()).toEqual({ status: 'completed' })
    } finally { await new Promise<void>((resolve, reject) => server.close(err => err ? reject(err) : resolve())) }
  })
})
