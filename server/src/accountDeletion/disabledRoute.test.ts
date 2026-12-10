import express from 'express'
import type { Server } from 'node:http'
import { describe, expect, it } from 'vitest'
import { createDisabledDeletionRoute } from './disabledRoute'

describe('disabled deletion route', () => {
  it.each([false, true])('returns 503 without mutating anything when env flag is %s', async enabled => {
    const app = express().use('/v1/account/deletion', createDisabledDeletionRoute(enabled))
    const server: Server = await new Promise(resolve => { const instance = app.listen(0, '127.0.0.1', () => resolve(instance)) })
    try {
      const base = `http://127.0.0.1:${(server.address() as {port: number}).port}/v1/account/deletion`
      expect((await fetch(base, { method: 'POST' })).status).toBe(503)
      expect((await fetch(base)).status).toBe(503)
    } finally {
      await new Promise<void>((resolve, reject) => server.close(error => error ? reject(error) : resolve()))
    }
  })
})
