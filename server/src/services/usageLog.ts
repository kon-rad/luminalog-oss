import { AsyncLocalStorage } from 'node:async_hooks'

export const usageContext = new AsyncLocalStorage<{ uid: string; route: string }>()

/** Only provider accounting data is recorded. No prompts or output text. */
export function logUsage(provider: string, requestedModel: string, payload: unknown): void {
  const context = usageContext.getStore()
  if (!context) return
  const data = payload && typeof payload === 'object' ? payload as Record<string, any> : {}
  const usage = data.usage && typeof data.usage === 'object' ? data.usage : {}
  const cost = data.cost && typeof data.cost === 'object' ? data.cost : {}
  const number = (v: unknown) => typeof v === 'number' && Number.isFinite(v) && v >= 0 ? v : null
  console.log(JSON.stringify({ event: 'ai_usage', uid: context.uid, route: context.route,
    timestamp: new Date().toISOString(), provider, requestedModel,
    model: typeof data.model === 'string' ? data.model : null,
    inputTokens: number(usage.prompt_tokens), outputTokens: number(usage.completion_tokens),
    totalTokens: number(usage.total_tokens), costUsd: number(cost.usd), costDiem: number(cost.diem) }))
}

/** Observe the existing response as consumed; do not clone or drain a stream. */
export function observeUsage(response: Response, provider: string, model: string, stream: boolean): Response {
  const context = usageContext.getStore()
  if (!context) return response
  const record = (payload: unknown) => usageContext.run(context, () => logUsage(provider, model, payload))
  if (!response.ok) { record(null); return response }
  if (!stream) {
    const json = response.json.bind(response)
    Object.defineProperty(response, 'json', { configurable: true, value: async () => {
      try {
        const value = await json()
        record(value)
        return value
      } catch (error) {
        record(null)
        throw error
      }
    } })
    return response
  }
  if (!response.body) return response
  const decoder = new TextDecoder()
  let pending = ''
  let logged = false
  const observeLine = (line: string) => {
    if (!line.startsWith('data:')) return
    try {
      const value = JSON.parse(line.slice(5).trim())
      if (!logged && (value.usage || value.cost)) { record(value); logged = true }
    } catch { /* partial or terminal event */ }
  }
  const reader = response.body.getReader()
  const body = new ReadableStream<Uint8Array>({
    async pull(controller) {
      try {
        const result = await reader.read()
        if (result.done) {
          observeLine(pending + decoder.decode())
          if (!logged) record(null)
          controller.close()
          return
        }
        pending += decoder.decode(result.value, { stream: true })
        const lines = pending.split('\n')
        pending = lines.pop() ?? ''
        for (const line of lines) observeLine(line)
        if (pending.length > 65536) pending = ''
        controller.enqueue(result.value)
      } catch (error) {
        if (!logged) record(null)
        controller.error(error)
      }
    },
    async cancel(reason) {
      if (!logged) record(null)
      await reader.cancel(reason)
    },
  })
  return new Response(body, { status: response.status, statusText: response.statusText, headers: response.headers })
}
