import { veniceModelOptions } from './veniceCatalog'

export const AI_PROVIDERS = ['default', 'venice', 'morpheus', 'together', 'openai', 'custom'] as const
export type AIProvider = typeof AI_PROVIDERS[number]
export type AISettings = { provider: AIProvider; model: string; baseURL: string }
export const DEFAULT_AI_SETTINGS: AISettings = { provider: 'default', model: '', baseURL: '' }
const anonymizedModels = new Set(veniceModelOptions().filter(model => model.privacy === 'anonymized' && !/venice/i.test(model.name)).map(model => model.id))

function activeSettings(saved: AISettings): AISettings {
  // Keep the old BYOK schema and key code for a future UI. Released clients
  // currently route every account through the managed, curated model list.
  return {
    provider: 'default',
    model: (saved.provider === 'default' || saved.provider === 'venice') && anonymizedModels.has(saved.model) ? (['gemini-4-neon', 'gemini-3-5-flash-lite'].includes(saved.model) ? 'gemini-3-5-flash' : saved.model) : '',
    baseURL: '',
  }
}

let owner: string | null = null
let settings: AISettings = { ...DEFAULT_AI_SETTINGS }
let apiKey = ''
let invalidStoredSettings = false
const storageKey = (uid: string) => `argo:ai-settings:${uid}`

export function validateAISettings(value: AISettings): AISettings {
  if (!AI_PROVIDERS.includes(value.provider)) throw new Error('Choose an AI provider.')
  const model = value.model.trim()
  const baseURL = value.provider === 'custom' ? value.baseURL.trim() : ''
  if (/[\r\n]/.test(model)) throw new Error('Enter a valid model ID.')
  if (baseURL) {
    const url = new URL(baseURL)
    if (url.protocol !== 'https:' || url.username || url.password || url.search || url.hash) {
      throw new Error('Use an HTTPS endpoint without credentials, query parameters or a fragment.')
    }
  }
  if (value.provider === 'custom' && !baseURL) throw new Error('Enter your custom HTTPS endpoint.')
  return { provider: value.provider, model, baseURL }
}

// Only this tab's active account can own the in-memory secret. Nothing secret
// is serialized, including when stored JSON contains unexpected properties.
export function setAIAccount(uid: string | null): void {
  if (owner === uid) return
  owner = uid
  apiKey = ''
  invalidStoredSettings = false
  settings = { ...DEFAULT_AI_SETTINGS }
  if (!uid || typeof window === 'undefined') return
  try {
    const raw = window.localStorage.getItem(storageKey(uid))
    if (raw !== null) settings = activeSettings(validateAISettings(JSON.parse(raw)))
  } catch {
    // Never substitute managed credentials when a saved personal configuration
    // cannot be read. Only an explicit successful settings save clears this.
    invalidStoredSettings = true
  }
}

export function getAISettings(uid: string): AISettings {
  setAIAccount(uid)
  return { ...settings }
}

export function saveAISettings(uid: string, value: AISettings): void {
  setAIAccount(uid)
  const next = validateAISettings(value)
  // Write before updating memory so a persistence failure can be reported.
  window.localStorage.setItem(storageKey(uid), JSON.stringify(next))
  if (next.provider !== settings.provider || next.baseURL !== settings.baseURL) apiKey = ''
  if (next.provider === 'default') apiKey = ''
  settings = next
  invalidStoredSettings = false
}

export function saveAIKey(uid: string, key: string): void {
  setAIAccount(uid)
  if (/[\r\n]/.test(key)) throw new Error('Enter a valid API key.')
  apiKey = key.trim()
}

export function removeAIKey(uid: string): void { setAIAccount(uid); apiKey = '' }
export function hasAIKey(uid: string): boolean { setAIAccount(uid); return Boolean(apiKey) }

// An explicit allowlist prevents keys from reaching embeddings, transcription,
// RAG indexing/search, media, or unrelated future AI endpoints.
export function aiRequestHeaders(path: string, uid: string | null): Record<string, string> {
  setAIAccount(uid)
  if (!uid || !['/api/ai/summary', '/api/ai/daily-prompt', '/api/ai/chat', '/api/ai/models'].includes(path)) return {}
  if (invalidStoredSettings) throw new Error('Saved AI settings are invalid. Explicitly save or reset your AI settings before using text AI.')
  if (settings.provider !== 'default' && !apiKey) throw new Error('Re-enter your API key in Settings for this session before using text AI.')
  if (path !== '/api/ai/models' && ['openai', 'custom'].includes(settings.provider) && !settings.model) {
    throw new Error('Choose a model ID in Settings before using text AI.')
  }
  const headers: Record<string, string> = {}
  if (settings.provider !== 'default') headers['X-Argo-AI-Provider'] = settings.provider
  if (settings.model) headers['X-Argo-AI-Model'] = settings.model
  if (settings.provider !== 'default' && apiKey) headers['X-Argo-AI-Key'] = apiKey
  if (settings.provider === 'custom' && settings.baseURL) headers['X-Argo-AI-Base-URL'] = settings.baseURL
  return headers
}
