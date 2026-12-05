// @vitest-environment jsdom
import { beforeEach, afterEach, expect, it, vi } from 'vitest'
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react'
vi.mock('@/lib/auth-context', () => ({ useAuth: () => ({ user: { uid: 'alice' } }) }))
const fetchModels = vi.hoisted(() => vi.fn())
vi.mock('@/lib/api/ai', () => ({ fetchAIModels: fetchModels }))
import { AccountAISettings } from './AISettingsCard'
import { aiRequestHeaders, getAISettings, saveAISettings, setAIAccount } from '@/lib/ai/settings'
import { veniceModelOptions } from '@/lib/ai/veniceCatalog'
function chooseProvider(name: string) {
  fireEvent.click(screen.getByRole('button', { name: /Provider ·/ }))
  fireEvent.click(screen.getByRole('dialog', { name: 'Provider' }).querySelectorAll('button')[['venice', 'morpheus', 'together', 'openai', 'custom'].indexOf(name) + 2])
}
beforeEach(() => { setAIAccount(null); localStorage.clear(); fetchModels.mockReset() })
afterEach(cleanup)
it('saves a masked memory-only key, clears the input, removes the key and requires re-entry', () => {
  const view = render(<AccountAISettings uid="alice" />)
  chooseProvider('venice')
  const input = screen.getByLabelText('Your API key') as HTMLInputElement
  expect(input.type).toBe('password')
  fireEvent.change(input, { target: { value: 'private-key' } })
  fireEvent.click(screen.getByText('Save settings'))
  expect(input.value).toBe('')
  expect(aiRequestHeaders('/api/ai/chat', 'alice')['X-Argo-AI-Key']).toBe('private-key')
  expect(localStorage.getItem('argo:ai-settings:alice')).not.toContain('private-key')
  fireEvent.click(screen.getByText('Remove session key'))
  expect(() => aiRequestHeaders('/api/ai/chat', 'alice')).toThrow(/Re-enter/)
  view.unmount(); setAIAccount(null)
  render(<AccountAISettings uid="alice" />)
  expect(screen.getByText(/API key required/)).toBeTruthy()
})
it('requires OpenAI model for inference but loads catalog and shows model privacy without one', async () => {
  fetchModels.mockResolvedValue({ provider: 'openai', models: [{ id: 'model-a', privacy: 'Model-specific policy' }] })
  render(<AccountAISettings uid="alice" />)
  chooseProvider('openai')
  fireEvent.change(screen.getByLabelText('Your API key'), { target: { value: 'secret' } })
  fireEvent.click(screen.getByText('Save settings'))
  expect(screen.getByRole('alert').textContent).toContain('Enter a model ID')
  fireEvent.click(screen.getByText('Save and load models'))
  await waitFor(() => expect(screen.getByText(/Catalog access succeeded/)).toBeTruthy())
  expect(screen.getByText('Model-specific policy')).toBeTruthy()
  expect(screen.getByText(/does not test model inference/)).toBeTruthy()
})
it('discloses custom journal inference context and no privacy guarantees', () => {
  render(<AccountAISettings uid="alice" />)
  chooseProvider('custom')
  expect(screen.getByText(/custom provider receives journal inference context/)).toBeTruthy()
})

it('ignores catalog results after unmount and does not populate another account', async () => {
  let resolve!: (value: { provider: string; models: { id: string }[] }) => void
  fetchModels.mockImplementation(() => new Promise(done => { resolve = done }))
  const view = render(<AccountAISettings uid="alice" />)
  fireEvent.click(screen.getByText('Save and load models'))
  view.unmount()
  setAIAccount(null)
  render(<AccountAISettings uid="bob" />)
  await act(async () => { resolve({ provider: 'alice-provider', models: [{ id: 'alice-model' }] }) })
  expect(screen.queryByText(/alice-provider/)).toBeNull()
  expect(screen.queryByDisplayValue('alice-model')).toBeNull()
})

it('shows the Venice model sheet without a key or discovery request and saves its selection', () => {
  render(<AccountAISettings uid="alice" />)
  chooseProvider('venice')
  fireEvent.click(screen.getByRole('button', { name: /Model ·/ }))
  const first = veniceModelOptions()[0]
  expect(screen.getByRole('dialog', { name: 'Model' }).textContent).toContain(first.name)
  expect(fetchModels).not.toHaveBeenCalled()
  fireEvent.click(screen.getByRole('button', { name: first.name }))
  fireEvent.change(screen.getByLabelText('Your API key'), { target: { value: 'session-key' } })
  fireEvent.click(screen.getByText('Save settings'))
  expect(getAISettings('alice').model).toBe(first.id)
})

it('keeps a saved Venice ID missing from the catalog without changing it to a default', () => {
  saveAISettings('alice', { provider: 'venice', model: 'previous-model', baseURL: '' })
  render(<AccountAISettings uid="alice" />)
  fireEvent.click(screen.getByRole('button', { name: /Model ·/ }))
  expect(screen.getByRole('dialog', { name: 'Model' }).textContent).toContain('previous-model')
  expect(getAISettings('alice').model).toBe('previous-model')
})

it('uses the account-specific Venice list after refresh, including an empty list', async () => {
  fetchModels.mockResolvedValueOnce({ provider: 'venice', models: [{ id: 'account-model' }] })
  render(<AccountAISettings uid="alice" />)
  chooseProvider('venice')
  fireEvent.change(screen.getByLabelText('Your API key'), { target: { value: 'session-key' } })
  fireEvent.click(screen.getByText('Save and load models'))
  await waitFor(() => expect(screen.getByText(/Catalog access succeeded/)).toBeTruthy())
  fireEvent.click(screen.getByRole('button', { name: /Model ·/ }))
  expect(screen.getByRole('dialog', { name: 'Model' }).textContent).toContain('account-model')
  fireEvent.click(screen.getByRole('button', { name: 'Close' }))
  fetchModels.mockResolvedValueOnce({ provider: 'venice', models: [] })
  fireEvent.click(screen.getByText('Save and load models'))
  await waitFor(() => expect(screen.getByText(/0 models available/)).toBeTruthy())
  fireEvent.click(screen.getByRole('button', { name: /Model ·/ }))
  expect(screen.getByRole('dialog', { name: 'Model' }).textContent).not.toContain('account-model')
})
