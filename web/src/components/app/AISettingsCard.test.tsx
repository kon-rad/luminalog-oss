// @vitest-environment jsdom
import { beforeEach, afterEach, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen } from '@testing-library/react'
vi.mock('@/lib/auth-context', () => ({ useAuth: () => ({ user: { uid: 'alice' } }) }))
import { AccountAISettings } from './AISettingsCard'
import { aiRequestHeaders, getAISettings, saveAISettings, setAIAccount } from '@/lib/ai/settings'
import { veniceModelOptions } from '@/lib/ai/veniceCatalog'

beforeEach(() => { setAIAccount(null); localStorage.clear() })
afterEach(cleanup)

it('offers one managed model choice and saves only after the selection changes', () => {
  render(<AccountAISettings uid="alice" />)
  const save = screen.getByRole('button', { name: 'Save' }) as HTMLButtonElement
  expect(save.disabled).toBe(true)
  expect(screen.getByText(/Current · Argo Managed · Gemini 3.5 Flash/)).toBeTruthy()
  expect(screen.queryByText(/Venice|API key|Load models|consent/i)).toBeNull()
  fireEvent.click(screen.getByRole('button', { name: /Model ·/ }))
  const choice = veniceModelOptions().find(option => !['gemini-3-5-flash', 'gemini-4-neon', 'gemini-3-5-flash-lite'].includes(option.id) && option.privacy === 'anonymized')!
  fireEvent.click(screen.getByRole('button', { name: choice.name }))
  expect(save.disabled).toBe(false)
  expect(getAISettings('alice').model).toBe('')
  fireEvent.click(save)
  expect(save.disabled).toBe(true)
  expect(getAISettings('alice')).toEqual({ provider: 'default', model: choice.id, baseURL: '' })
  expect(aiRequestHeaders('/api/ai/chat', 'alice')).toEqual({ 'X-Argo-AI-Model': choice.id })
})

it('does not offer models whose catalog privacy is not anonymized', () => {
  render(<AccountAISettings uid="alice" />)
  fireEvent.click(screen.getByRole('button', { name: /Model ·/ }))
  const privateModel = veniceModelOptions().find(option => option.privacy !== 'anonymized')!
  expect(screen.queryByRole('button', { name: privateModel.name })).toBeNull()
  expect(screen.getByText('Model privacy: anonymized.', { exact: false })).toBeTruthy()
})

it('uses managed routing for a previously saved personal provider', () => {
  saveAISettings('alice', { provider: 'venice', model: 'gemini-4-neon', baseURL: '' })
  setAIAccount(null)
  render(<AccountAISettings uid="alice" />)
  expect(getAISettings('alice')).toEqual({ provider: 'default', model: 'gemini-3-5-flash', baseURL: '' })
  expect(aiRequestHeaders('/api/ai/chat', 'alice')).toEqual({ 'X-Argo-AI-Model': 'gemini-3-5-flash' })
  expect(screen.queryByText(/API key|Venice/)).toBeNull()
  fireEvent.click(screen.getByRole('button', { name: /Model ·/ }))
  expect(screen.getByRole('button', { name: /Gemini 3.5 Flash \(recommended\)/ }).querySelector('[aria-label="Selected"]')).toBeTruthy()
})
