'use client'

import { useEffect, useRef, useState } from 'react'
import { useAuth } from '@/lib/auth-context'
import { fetchAIModels } from '@/lib/api/ai'
import { VENICE_CATALOG_DATE, veniceModelOptions } from '@/lib/ai/veniceCatalog'
import {
  AI_PROVIDERS, getAISettings, saveAISettings, saveAIKey, removeAIKey, hasAIKey,
  type AISettings,
} from '@/lib/ai/settings'

export default function AISettingsCard() {
  const { user } = useAuth()
  return user ? <AccountAISettings key={user.uid} uid={user.uid} /> : null
}

export function AccountAISettings({ uid }: { uid: string }) {
  const mounted = useRef(true)
  useEffect(() => { mounted.current = true; return () => { mounted.current = false } }, [])
  const [config, setConfig] = useState(() => getAISettings(uid))
  const [keyInput, setKeyInput] = useState('')
  const [keySaved, setKeySaved] = useState(() => hasAIKey(uid))
  const [models, setModels] = useState<{ id: string; privacy?: string }[]>([])
  const [catalogLoaded, setCatalogLoaded] = useState(false)
  const [status, setStatus] = useState('')
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState('')
  const fieldStyle = { background: 'var(--surfaceAlt)', color: 'var(--text)', border: '1px solid var(--hairline2)' }
  const veniceModels = veniceModelOptions(catalogLoaded ? models : undefined)
  const selectedVeniceModel = veniceModels.find(model => model.id === config.model)

  function change(next: AISettings) {
    // Clear an old credential immediately when its destination changes.
    if (next.provider !== config.provider || next.baseURL !== config.baseURL) {
      removeAIKey(uid)
      setKeyInput('')
      setKeySaved(false)
    }
    setConfig(next)
    setModels([])
    setCatalogLoaded(false)
    setStatus('')
    setError('')
  }

  function save(requireModel = true): boolean {
    try {
      if (requireModel && ['openai', 'custom'].includes(config.provider) && !config.model.trim()) {
        setError('Enter a model ID for OpenAI or custom inference. You can load the catalog first without one.')
        return false
      }
      saveAISettings(uid, config)
      if (keyInput.trim() && config.provider !== 'default') saveAIKey(uid, keyInput)
      setKeyInput('')
      setKeySaved(hasAIKey(uid))
      setError('')
      setStatus('Settings saved for this account in this browser.')
      return true
    } catch {
      setError('Could not save. Use a valid model ID and an HTTPS endpoint without credentials or query parameters. Browser storage must be available.')
      return false
    }
  }

  async function test() {
    if (!save(false)) return
    setBusy(true)
    setStatus('')
    try {
      const result = await fetchAIModels()
      if (!mounted.current) return
      if (!Array.isArray(result.models) || (config.provider !== 'default' && result.provider !== config.provider)) {
        throw new Error('Unexpected provider catalog')
      }
      setModels(result.models)
      setCatalogLoaded(true)
      setStatus(`Catalog access succeeded for ${result.provider}. ${result.models.length} models available. This does not test model inference.`)
    } catch {
      if (!mounted.current) return
      setModels([])
      setCatalogLoaded(false)
      setError(config.provider === 'venice'
        ? 'Could not load your account catalog. The bundled model list is still available. Check your session API key. No fallback was attempted.'
        : 'Catalog access failed. Check your session API key, provider and endpoint. You can still enter a model ID manually. No fallback was attempted.')
    } finally { if (mounted.current) setBusy(false) }
  }

  return (
    <section className="card flex flex-col gap-3 p-4" aria-labelledby="ai-settings-title">
      <h2 id="ai-settings-title" className="text-sm font-semibold uppercase tracking-wide" style={{ color: 'var(--text2)' }}>
        Text AI and model
      </h2>
      <p className="text-sm" style={{ color: 'var(--text2)' }}>
        Applies to summaries, daily prompts and text chat only. Embeddings and transcription keep their existing configuration.
        Provider, model and endpoint preferences are saved for this account in this browser.
        A compatible API is not a privacy guarantee. Privacy varies by model, including on Venice; check the selected model’s terms.
      </p>
      <fieldset disabled={busy} className="flex flex-col gap-3">
        <label className="flex flex-col gap-1 text-sm">
          Provider
          <select className="rounded-btn p-2" style={fieldStyle} value={config.provider}
            onChange={event => change({ ...config, provider: event.target.value as AISettings['provider'] })}>
            {AI_PROVIDERS.map(provider => <option key={provider} value={provider}>
              {provider === 'default' ? 'Default (Argo-managed)' : provider === 'openai' ? 'OpenAI' : provider[0].toUpperCase() + provider.slice(1)}
            </option>)}
          </select>
        </label>
        <p className="text-sm" style={{ color: 'var(--text2)' }}>
          {config.provider === 'default'
            ? 'Uses Argo’s current server provider and managed credentials. You may override its text model below.'
            : 'Uses your own API key and provider billing. A session key is required; Argo-managed credentials will not be used as a fallback.'}
        </p>
        {config.provider === 'custom' && <>
          <label className="flex flex-col gap-1 text-sm">
            Custom API endpoint
            <input type="url" className="rounded-btn p-2" style={fieldStyle} value={config.baseURL}
              placeholder="https://provider.example/v1" autoComplete="off" spellCheck={false}
              onChange={event => change({ ...config, baseURL: event.target.value })} />
          </label>
          <p className="text-sm" style={{ color: 'var(--danger)' }}>
            Your custom provider receives journal inference context, including journal text used for summaries, prompts and chat.
            Argo makes no privacy guarantees for custom providers. Use only an endpoint you trust.
          </p>
        </>}
        {config.provider === 'venice' ? <>
          <label className="flex flex-col gap-1 text-sm">
            Model
            <select aria-label="Model" className="rounded-btn p-2" style={fieldStyle} value={config.model}
              onChange={event => { setConfig({ ...config, model: event.target.value }); setStatus('') }}>
              <option value="">Venice default</option>
              {config.model && !selectedVeniceModel &&
                <option value={config.model}>{config.model} (saved model, not listed)</option>}
              {veniceModels.map(model => <option key={model.id} value={model.id}>{model.name} ({model.id})</option>)}
            </select>
          </label>
          <p className="text-sm" style={{ color: 'var(--text2)' }}>
            {catalogLoaded ? 'Showing the models returned for your API key.'
              : `Models checked ${VENICE_CATALOG_DATE}. Your API key may have a different model list.`}
          </p>
          {selectedVeniceModel?.privacy && <p className="text-sm" style={{ color: 'var(--text2)' }}>
            Provider-reported privacy: {selectedVeniceModel.privacy}
          </p>}
        </> : <label className="flex flex-col gap-1 text-sm">
          Model ID {['openai', 'custom'].includes(config.provider) ? '(required for inference)' : '(optional)'}
          <input className="rounded-btn p-2" style={fieldStyle} value={config.model}
            list="ai-model-options" placeholder="Provider default or enter a model ID" autoComplete="off" spellCheck={false}
            onChange={event => { setConfig({ ...config, model: event.target.value }); setStatus('') }} />
          <datalist id="ai-model-options">{models.map(model => <option key={model.id} value={model.id}>{typeof model.privacy === 'string' ? model.privacy : 'Privacy unspecified'}</option>)}</datalist>
        </label>}
        {config.provider !== 'default' && <>
          <label className="flex flex-col gap-1 text-sm">
            Your API key
            <input type="password" className="rounded-btn p-2" style={fieldStyle} value={keyInput}
              autoComplete="off" spellCheck={false} autoCapitalize="none"
              placeholder={keySaved ? 'Key saved in memory for this session' : 'Enter your provider API key'}
              onChange={event => setKeyInput(event.target.value)} />
          </label>
          <p className="text-sm" role="status" style={{ color: 'var(--text2)' }}>
            {keySaved ? 'Your session key is ready.' : 'API key required. Text AI is blocked until you enter and save your key.'}
            {' '}Keys stay in this tab’s memory only, and are sent through Argo to your selected provider.
            Reloading, closing this tab, signing out, switching accounts, or changing provider or endpoint clears the key. Re-enter it next session.
          </p>
          <button type="button" className="self-start text-sm font-semibold" style={{ color: 'var(--danger)' }}
            onClick={() => { removeAIKey(uid); setKeyInput(''); setKeySaved(false); setStatus('Session API key removed.'); setError('') }}>
            Remove session key
          </button>
        </>}
        <div className="flex flex-wrap gap-3">
          <button type="button" onClick={() => save()} className="rounded-btn px-3 py-2 text-sm font-semibold"
            style={{ background: 'var(--accent)', color: 'var(--surface)' }}>Save settings</button>
          <button type="button" onClick={() => void test()} className="rounded-btn px-3 py-2 text-sm font-semibold"
            style={{ color: 'var(--accent)', border: '1px solid var(--hairline2)' }}>
            {busy ? 'Loading…' : 'Save and load models'}
          </button>
        </div>
      </fieldset>
      {status && <p role="status" className="text-sm" style={{ color: 'var(--text2)' }}>{status}</p>}
      {error && <p role="alert" className="text-sm" style={{ color: 'var(--danger)' }}>{error}</p>}
    </section>
  )
}
