'use client'

import { useEffect, useRef, useState } from 'react'
import { useAuth } from '@/lib/auth-context'
import { VENICE_CATALOG_DATE, veniceModelOptions } from '@/lib/ai/veniceCatalog'
import { getAISettings, saveAISettings } from '@/lib/ai/settings'

export default function AISettingsCard() {
  const { user } = useAuth()
  return user ? <AccountAISettings key={user.uid} uid={user.uid} /> : null
}

export function AccountAISettings({ uid }: { uid: string }) {
  const saved = getAISettings(uid)
  const [savedModel, setSavedModel] = useState(saved.model)
  const [model, setModel] = useState(saved.model)
  const [status, setStatus] = useState('')
  const [error, setError] = useState('')
  const [openChoice, setOpenChoice] = useState(false)
  const options = veniceModelOptions().filter(option => option.privacy === 'anonymized' && !/venice/i.test(option.name))
  const selected = options.find(option => option.id === model)
  const active = options.find(option => option.id === savedModel)
  const dirty = model !== savedModel
  const label = (value: string, name?: string) => name || value || 'DeepSeek V4.1 Flash Uncensored (recommended)'

  function save() {
    try {
      saveAISettings(uid, { provider: 'default', model, baseURL: '' })
      setSavedModel(model)
      setStatus('AI model saved for this account in this browser.')
      setError('')
    } catch {
      setError('Could not save the AI model. Browser storage must be available.')
    }
  }

  return (
    <section className="card flex flex-col gap-3 p-4" aria-labelledby="ai-settings-title">
      <p className="text-sm font-semibold" style={{ color: 'var(--text)' }}>
        Current · Argo Managed · {label(savedModel, active?.name)}
      </p>
      <h2 id="ai-settings-title" className="text-sm font-semibold uppercase tracking-wide" style={{ color: 'var(--text2)' }}>
        AI model
      </h2>
      <p className="text-sm" style={{ color: 'var(--text2)' }}>
        Choose an Argo Managed model for text chat, summaries and daily prompts. Embeddings and transcription keep their existing configuration.
      </p>
      <button type="button" className="rounded-btn p-2 text-left text-sm"
        style={{ background: 'var(--surfaceAlt)', color: 'var(--text)', border: '1px solid var(--hairline2)' }}
        onClick={() => setOpenChoice(true)}>Model · {label(model, selected?.name)}</button>
      <p className="text-sm" style={{ color: 'var(--text2)' }}>Models checked {VENICE_CATALOG_DATE}. Privacy varies by model.</p>
      {error && <p role="alert" className="text-sm" style={{ color: 'var(--danger)' }}>{error}</p>}
      {status && <p role="status" className="text-sm" style={{ color: 'var(--text2)' }}>{status}</p>}
      <div className="flex justify-end">
        <button type="button" onClick={save} disabled={!dirty} className="rounded-btn px-4 py-2 text-sm font-semibold"
          style={{ background: dirty ? 'var(--accent)' : 'var(--surfaceAlt)', color: dirty ? 'var(--surface)' : 'var(--text2)' }}>Save</button>
      </div>
      {openChoice && <ChoiceSheet title="Model" selected={model === 'deepseek-v4-1-flash-uncensored' ? '' : model}
        choices={[{ value: '', label: 'DeepSeek V4.1 Flash Uncensored (recommended)' }, ...options.filter(option => !['gemini-4-neon', 'gemini-3-5-flash-lite'].includes(option.id)).map(option => ({ value: option.id, label: option.name }))]}
        onClose={() => setOpenChoice(false)} onSelect={value => { setModel(value); setStatus('') }} />}
    </section>
  )
}

function ChoiceSheet({ title, selected, choices, onSelect, onClose }: {
  title: string
  selected: string
  choices: { value: string; label: string }[]
  onSelect: (value: string) => void
  onClose: () => void
}) {
  const touchStart = useRef<number | null>(null)
  useEffect(() => {
    const dismiss = (event: KeyboardEvent) => { if (event.key === 'Escape') onClose() }
    window.addEventListener('keydown', dismiss)
    return () => window.removeEventListener('keydown', dismiss)
  }, [onClose])

  return <div className="fixed inset-0 z-50 flex items-end" role="presentation"
    style={{ background: 'rgba(0,0,0,.45)' }} onClick={event => { if (event.target === event.currentTarget) onClose() }}>
    <div role="dialog" aria-modal="true" aria-label={title} className="w-full rounded-t-xl p-4"
      style={{ background: 'var(--surface)', color: 'var(--text)', maxHeight: '80dvh' }}>
      <div className="mb-3 flex items-center justify-between"
        onTouchStart={event => { touchStart.current = event.touches[0].clientY }}
        onTouchEnd={event => { if (touchStart.current !== null && event.changedTouches[0].clientY - touchStart.current > 100) onClose() }}>
        <h2 className="text-base font-semibold">{title}</h2>
        <button type="button" aria-label="Close" className="p-2" onClick={onClose}>✕</button>
      </div>
      <div className="overflow-y-auto" style={{ maxHeight: '65dvh' }}>
        {choices.map(choice => <button type="button" key={choice.value}
          className="flex w-full items-center justify-between border-b py-3 text-left"
          style={{ borderColor: 'var(--hairline2)' }}
          onClick={() => { onSelect(choice.value); onClose() }}>
          <span>{choice.label}</span>{selected === choice.value && <span aria-label="Selected">✓</span>}
        </button>)}
      </div>
    </div>
  </div>
}
