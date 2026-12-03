import { AsyncLocalStorage } from 'node:async_hooks'
import type { RequestHandler } from 'express'

export type SelectedProvider = 'venice' | 'morpheus' | 'together' | 'openai' | 'custom'
export interface AiSelection {
  provider?: SelectedProvider
  model?: string
  key?: string
  baseUrl?: string
}
export const aiSelection = new AsyncLocalStorage<AiSelection>()
export class AiSelectionError extends Error {
  status = 400
}

/** The store is never written to a user record or a process-global provider. */
export const aiSelectionMiddleware: RequestHandler = (req, res, next) => {
  try {
    const read = (name: string, max: number): string | undefined => {
      const value = req.headers[name]
      if (value === undefined) return undefined
      if (typeof value !== 'string' || !value.trim() || value.length > max || /[\x00-\x1f\x7f]/.test(value)) {
        throw new AiSelectionError('Invalid AI selection header')
      }
      return value.trim()
    }
    const provider = read('x-argo-ai-provider', 32)
    if (provider && !['venice', 'morpheus', 'together', 'openai', 'custom'].includes(provider)) {
      throw new AiSelectionError('Unsupported AI provider')
    }
    const selection: AiSelection = {
      provider: provider as SelectedProvider | undefined,
      model: read('x-argo-ai-model', 256),
      key: read('x-argo-ai-key', 8192),
      baseUrl: read('x-argo-ai-base-url', 2048),
    }
    if (selection.baseUrl && provider !== 'custom') throw new AiSelectionError('Base URL requires provider=custom')
    if (provider === 'custom') {
      if (!selection.baseUrl) throw new AiSelectionError('Custom provider requires a base URL')
      validateCustomUrl(selection.baseUrl)
    }
    if ((provider === 'custom' || provider === 'openai') && !selection.key) {
      throw new AiSelectionError('Selected provider requires an API key')
    }
    res.setHeader('X-Argo-AI-Scope', 'chat; embeddings=server-default; stt=server-default')
    res.setHeader('Cache-Control', 'no-store')
    const selected = Object.values(selection).some(value => value !== undefined)
    aiSelection.run(selected ? selection : {}, next)
  } catch (error) {
    res.status(400).json({ error: error instanceof AiSelectionError ? error.message : 'Invalid AI selection' })
  }
}

export function hasAiSelection(): boolean {
  return Object.values(aiSelection.getStore() ?? {}).some(value => value !== undefined)
}

export function validateCustomUrl(value: string): URL {
  let url: URL
  try { url = new URL(value) } catch { throw new AiSelectionError('Invalid custom base URL') }
  if (url.protocol !== 'https:' || url.username || url.password || url.search || url.hash || !url.hostname) {
    throw new AiSelectionError('Custom base URL must be HTTPS without credentials, query or fragment')
  }
  return url
}
