/** @vitest-environment jsdom */
import { afterEach, expect, it, vi } from 'vitest'
import { act, cleanup, fireEvent, render, screen, within } from '@testing-library/react'
import { ThemeProvider } from '@/lib/theme'
import themes from '@/lib/journalThemes.json'
import Appearance from './Appearance'

function mount() {
  const media = Object.assign(new EventTarget(), { matches: false })
  vi.stubGlobal('matchMedia', () => media)
  render(<ThemeProvider><Appearance /></ThemeProvider>)
  return media
}

afterEach(() => {
  cleanup()
  localStorage.clear()
  vi.unstubAllGlobals()
})

const current = () => document.documentElement.dataset.journalTheme
const click = (name: string | RegExp) => fireEvent.click(screen.getByRole('button', { name }))

it('previews a dark palette independently, then follows a system change', () => {
  const media = mount()
  expect(screen.queryByRole('combobox')).toBeNull()
  for (const theme of themes) {
    expect(screen.getByRole('button', { name: theme.name }).style.background).toBeTruthy()
  }
  click('Midnight')
  expect(current()).toBe('paper')
  expect(screen.getByText('Midnight · dark')).toBeTruthy()
  expect(screen.getByRole('article').style.background).toEqual(
    screen.getByRole('button', { name: 'Midnight' }).style.background)
  act(() => {
    media.matches = true
    media.dispatchEvent(new Event('change'))
  })
  expect(current()).toBe('midnight')
  expect(screen.queryByText(/Use Midnight now/)).toBeNull()
})

it('persists fixed appearance settings and restores defaults', () => {
  mount()
  click('Midnight')
  click(/Use Midnight now/)
  fireEvent.change(screen.getByRole('slider'), { target: { value: '5' } })
  for (const [name, option] of [['Density', 'compact'], ['Corners', 'soft']]) {
    fireEvent.click(within(screen.getByRole('group', { name })).getByText(option))
  }
  cleanup()
  mount()
  expect(current()).toBe('midnight')
  expect(screen.getByRole('switch').getAttribute('aria-checked')).toBe('false')
  expect(document.documentElement.style.fontSize).toBe('125%')
  expect(document.documentElement.style.getPropertyValue('--r-card')).toBe('16px')
  expect(screen.getByText('compact').getAttribute('aria-pressed')).toBe('true')
  click('Reset to Argo defaults')
  expect(current()).toBe('paper')
  expect(document.documentElement.style.fontSize).toBe('100%')
  expect(screen.getByRole('switch').getAttribute('aria-checked')).toBe('true')
})
