'use client'

import { createContext, useContext, useEffect, useState, ReactNode } from 'react'
import themes from './journalThemes.json'

export type ThemeMode = 'system' | 'light' | 'dark'
const defaults = { theme: 'paper', light: 'paper', dark: 'ink', follow: true,
  density: 'default', corners: 'default', step: 3 }
type Preferences = typeof defaults
const key = 'll-appearance-v1'
const densities = ['compact', 'default', 'comfortable']
const corners = ['square', 'default', 'soft']

function restore(): Preferences {
  try {
    const saved = JSON.parse(localStorage.getItem(key) || 'null')
    if (!saved) {
      const old = localStorage.getItem('ll-theme')
      return old === 'light' || old === 'dark'
        ? { ...defaults, follow: false, theme: old === 'dark' ? 'ink' : 'paper' } : defaults
    }
    return {
      theme: themes.find(t => t.id === saved.theme)?.id ?? 'paper',
      light: themes.find(t => !t.isDark && t.id === saved.light)?.id ?? 'paper',
      dark: themes.find(t => t.isDark && t.id === saved.dark)?.id ?? 'ink',
      follow: saved.follow !== false,
      step: [1,2,3,4,5].includes(saved.step) ? saved.step : 3,
      density: densities.includes(saved.density) ? saved.density : 'default',
      corners: corners.includes(saved.corners) ? saved.corners : 'default',
    }
  } catch { return defaults }
}

const ThemeContext = createContext<{
  mode: ThemeMode
  resolvedMode: 'light' | 'dark'
  setMode: (mode: ThemeMode) => void
  prefs: Preferences
  update: (patch: Partial<Preferences>) => void
}>({ mode: 'system', resolvedMode: 'light', setMode: () => {}, prefs: defaults, update: () => {} })

export function ThemeProvider({ children }: { children: ReactNode }) {
  const [prefs, setPrefs] = useState(defaults)
  const [ready, setReady] = useState(false)
  const [dark, setDark] = useState(false)
  useEffect(() => { setPrefs(restore()); setReady(true) }, [])
  useEffect(() => {
    if (!ready || !prefs.follow || !window.matchMedia) return
    const media = window.matchMedia('(prefers-color-scheme: dark)')
    const sync = () => setDark(media.matches)
    sync()
    media.addEventListener('change', sync)
    return () => media.removeEventListener('change', sync)
  }, [ready, prefs.follow])
  const id = prefs.follow ? (dark ? prefs.dark : prefs.light) : prefs.theme
  const theme = themes.find(t => t.id === id) ?? themes[0]
  const resolvedMode = theme.isDark ? 'dark' : 'light'
  useEffect(() => {
    if (!ready) return
    const root = document.documentElement
    const c = theme.colors
    const d = densities.indexOf(prefs.density)
    const r = corners.indexOf(prefs.corners)
    const scale = [0.94,0.97,1,1.07,1.15][prefs.step - 1]
    const styles: Record<string, string> = {
      '--bg': c.background, '--bgElev': c.backgroundElevated, '--surface': c.card,
      '--surfaceAlt': c.backgroundElevated, '--text': c.textPrimary, '--text2': c.textSecondary,
      '--text3': c.textTertiary, '--accent': c.accent, '--accentDeep': c.accentText,
      '--accentSoft': c.accentTint, '--accentTint': c.accentTint, '--danger': c.danger,
      '--hairline': c.line, '--hairline2': c.line, '--onAccent': c.onAccent,
      '--r-card': [4,8,16][r]+'px', '--r-btn': [4,8,14][r]+'px',
      '--journal-padding': [8,10,14][d]*scale+'px '+[10,12,16][d]*scale+'px',
      '--journal-gap': [6,8,12][d]*scale+'px',
      'font-size': [90,95,100,112,125][prefs.step - 1]+'%', 'color-scheme': resolvedMode,
    }
    const previous = Object.keys(styles).map(name => [name, root.style.getPropertyValue(name)])
    root.classList.toggle('dark', theme.isDark)
    root.dataset.journalTheme = theme.id
    for (const [name, value] of Object.entries(styles)) root.style.setProperty(name, value)
    return () => {
      root.classList.remove('dark')
      delete root.dataset.journalTheme
      for (const [name, value] of previous) root.style.setProperty(name, value)
    }
  }, [ready, prefs, theme, resolvedMode])
  function update(patch: Partial<Preferences>) {
    const next = { ...prefs, ...patch }
    setPrefs(next)
    try { localStorage.setItem(key, JSON.stringify(next)) } catch { /* In-memory preferences remain usable. */ }
  }
  function setMode(mode: ThemeMode) {
    update(mode === 'system' ? { follow: true } : { follow: false, theme: prefs[mode] })
    try { localStorage.setItem('ll-theme', mode) } catch { /* Storage disabled. */ }
  }
  return <ThemeContext.Provider value={{ mode: prefs.follow ? 'system' : resolvedMode, resolvedMode, setMode, prefs, update }}>
    {children}
  </ThemeContext.Provider>
}

export const useTheme = () => useContext(ThemeContext)

export function ThemeToggle() {
  const { prefs, update } = useTheme()
  const picker = (label: string, field: 'theme' | 'light' | 'dark' | 'density' | 'corners', options: string[]) =>
    <label className="flex flex-wrap items-center justify-between gap-2">{label}
      <select className="min-h-11 max-w-full rounded-btn border px-3 capitalize" style={{background:'var(--surfaceAlt)',borderColor:'var(--hairline)'}}
        value={prefs[field]} onChange={e => update({ [field]: e.target.value })}>
        {options.map(id => <option value={id} key={id}>{themes.find(t => t.id === id)?.name ?? id}</option>)}
      </select>
    </label>
  return <>
    <label className="flex min-h-11 items-center justify-between">Match system
      <input type="checkbox" className="size-5" checked={prefs.follow} onChange={e => update({ follow: e.target.checked })}/>
    </label>
    {prefs.follow ? <>
      {picker('Light theme', 'light', themes.filter(t => !t.isDark).map(t => t.id))}
      {picker('Dark theme', 'dark', themes.filter(t => t.isDark).map(t => t.id))}
    </> : picker('Theme', 'theme', themes.map(t => t.id))}
    <label>Text size · {prefs.step} of 5
      <input className="block min-h-11 w-full" type="range" min="1" max="5" value={prefs.step} onChange={e => update({ step: Number(e.target.value) })}/>
    </label>
    {picker('Density', 'density', densities)}
    {picker('Corners', 'corners', corners)}
    <button className="min-h-11 text-left font-semibold" style={{color:'var(--accentDeep)'}} onClick={() => update(defaults)}>Reset to Argo defaults</button>
  </>
}
