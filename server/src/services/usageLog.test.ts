import { describe, expect, it, vi } from 'vitest'
import { logUsage, observeUsage, usageContext } from './usageLog'

describe('AI usage accounting', () => {
  it('records provider usage without prompt or completion text', async () => {
    const log = vi.spyOn(console, 'log').mockImplementation(() => {})
    await usageContext.run({ uid: 'user-a', route: '/v1/ai/chat' }, async () => {
      const response = observeUsage(new Response(JSON.stringify({ model: 'model-a', choices: [{ message: { content: 'private' } }],
        usage: { prompt_tokens: 12, completion_tokens: 3, total_tokens: 15 }, cost: { usd: 0.002, diem: 0 } })), 'venice', 'requested', false)
      expect(((await response.json()) as any).choices[0].message.content).toBe('private')
    })
    const item = JSON.parse(String(log.mock.calls[0][0]))
    expect(item).toMatchObject({ uid: 'user-a', model: 'model-a', inputTokens: 12, outputTokens: 3, totalTokens: 15, costUsd: 0.002 })
    expect(JSON.stringify(item)).not.toContain('private')
    log.mockRestore()
  })
  it('passes through split streaming chunks and logs the final usage', async () => {
    const log = vi.spyOn(console, 'log').mockImplementation(() => {})
    const wire = 'data: {"choices":[{"delta":{"content":"private"}}]}\n\ndata: {"model":"model-b","usage":{"prompt_tokens":5,"completion_tokens":2,"total_tokens":7},"cost":{"usd":0.001}}\n\ndata: [DONE]\n\n'
    const bytes = new TextEncoder().encode(wire)
    const input = new ReadableStream<Uint8Array>({ start(c) { c.enqueue(bytes.slice(0, 27)); c.enqueue(bytes.slice(27)); c.close() } })
    await usageContext.run({ uid: 'user-b', route: '/v1/ai/chat' }, async () => {
      const response = observeUsage(new Response(input), 'venice', 'model-b', true)
      expect(await response.text()).toBe(wire)
    })
    expect(JSON.parse(String(log.mock.calls[0][0]))).toMatchObject({ uid: 'user-b', inputTokens: 5, costUsd: 0.001 })
    expect(JSON.stringify(log.mock.calls)).not.toContain('private')
    log.mockRestore()
  })
  it('records unknown usage for a cancelled stream', async () => {
    const log = vi.spyOn(console, 'log').mockImplementation(() => {})
    const input = new ReadableStream<Uint8Array>({ start(c) { c.enqueue(new TextEncoder().encode('data: {}\n\n')) } })
    await usageContext.run({ uid: 'u', route: '/v1/ai/chat' }, async () => {
      const response = observeUsage(new Response(input), 'venice', 'm', true)
      const reader = response.body!.getReader()
      await reader.read()
      await reader.cancel()
    })
    expect(JSON.parse(String(log.mock.calls[0][0]))).toMatchObject({ uid: 'u', costUsd: null, totalTokens: null })
    log.mockRestore()
  })
  it('keeps unknown usage and cost null, not zero', () => {
    const log = vi.spyOn(console, 'log').mockImplementation(() => {})
    usageContext.run({ uid: 'u', route: '/v1/ai/chat' }, () => logUsage('venice', 'm', null))
    expect(JSON.parse(String(log.mock.calls[0][0]))).toMatchObject({ inputTokens: null, outputTokens: null, costUsd: null })
    log.mockRestore()
  })
})
