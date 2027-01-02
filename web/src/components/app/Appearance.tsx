'use client'

import { useState, type CSSProperties } from 'react'
import Link from 'next/link'
import { Check, ChevronLeft, ChevronRight, Moon, RotateCcw, Sun } from 'lucide-react'
import themes from '@/lib/journalThemes.json'
import { defaults, useTheme } from '@/lib/theme'

type Theme = typeof themes[number]
const sizes = ['Smallest', 'Small', 'Default', 'Large', 'Largest']

function Swatch({theme, small = false}: {theme: Theme; small?: boolean}) {
  const c = theme.colors
  return <span aria-hidden="true" className={small ? 'swatch swatch-small' : 'swatch'}
    style={{background:c.background, borderColor:c.line, color:c.textPrimary}}>
    <span className="serif">Aa</span>
    <span className="swatch-lines">
      <i style={{background:c.textPrimary}}/>
      <i style={{background:c.textSecondary}}/>
      <i style={{background:c.accent}}/>
    </span>
  </span>
}

function useCurrentTheme() {
  const {prefs, resolvedMode} = useTheme()
  const id = prefs.follow ? prefs[resolvedMode] : prefs.theme
  return themes.find(t=>t.id===id) ?? themes[0]
}

export function AppearanceLink() {
  const active = useCurrentTheme()
  const {prefs} = useTheme()
  return <Link href="/settings/appearance" className="settings-row">
    <Swatch theme={active} small/>
    <span className="flex-1">
      <strong>Appearance</strong>
      <span className="settings-detail">{active.name} · {sizes[prefs.step-1]} text</span>
    </span>
    <ChevronRight size={17} aria-hidden="true"/>
  </Link>
}

function Choices({field, values}: {field:'density'|'corners'; values:string[]}) {
  const {prefs,update} = useTheme()
  const label = field === 'density' ? 'Density' : 'Corners'
  return <fieldset>
    <legend className="app-label">{label}</legend>
    <div className="appearance-options">
      {values.map(value=><button key={value} type="button" aria-pressed={prefs[field]===value}
        onClick={()=>update({[field]:value})}>{value}</button>)}
    </div>
  </fieldset>
}

function Palette({group,onChoose}: {onChoose:(theme:Theme)=>void; group:'theme'|'light'|'dark'}) {
  const {prefs,update} = useTheme()
  const Icon = group === 'dark' ? Moon : Sun
  return <fieldset>
    <legend className="app-label">
      {group === 'theme' ? 'Theme' : <span className="inline-flex items-center gap-2">
        <Icon size={14}/> {group} theme
      </span>}
    </legend>
    <div className="appearance-grid">
      {themes.filter(t=>group==='theme'||t.isDark===(group==='dark')).map(theme=>{
        const selected = prefs[group]===theme.id
        const c=theme.colors
        return <button type="button" key={theme.id} aria-pressed={selected}
          onClick={()=>{update({[group]:theme.id}); onChoose(theme)}} className="palette-tile"
          style={{background:c.card,color:c.textPrimary,borderColor:selected?c.accent:c.line}}>
          <Swatch theme={theme}/>
          <span className="flex items-center justify-between gap-1">{theme.name}
            {selected && <Check aria-hidden="true" color={c.accentText} size={17} strokeWidth={2.6}/>}
          </span>
        </button>
      })}
    </div>
  </fieldset>
}

export default function Appearance() {
  const {prefs,update}=useTheme()
  const theme=useCurrentTheme()
  const [choice,setChoice] = useState<Theme>()
  const preview = choice ?? theme
  const c = preview.colors
  const sampleStyle = {
    background:c.card, color:c.textPrimary, borderColor:c.line,
    '--text':c.textPrimary, '--text2':c.textSecondary,
    '--accentSoft':c.accentTint, '--accentDeep':c.accentText,
  } as CSSProperties
  return <div className="app-page">
    <header>
      <Link href="/settings" className="app-back"><ChevronLeft size={17}/>Settings</Link>
      <h1 className="app-title">Appearance</h1>
    </header>
    <div className="appearance-layout">
      <div className="appearance-main">
        <div className="card">
          <button type="button" role="switch" aria-checked={prefs.follow} className="system-choice"
            onClick={()=>{setChoice(undefined); update(prefs.follow ? {follow:false,theme:theme.id} :
              {follow:true,[theme.isDark?'dark':'light']:theme.id})}}>
            Match system
            <span className="app-switch" aria-hidden="true"><i/></span>
          </button>
          <p className="settings-detail">{prefs.follow
            ? 'Using '+theme.name+' now. Your device switches between your light and dark choices.'
            : 'Use one theme throughout Argo.'}</p>
        </div>
        {prefs.follow ? <><Palette onChoose={setChoice} group="light"/><Palette onChoose={setChoice} group="dark"/></> : <Palette onChoose={setChoice} group="theme"/>}
      </div>
      <div className="appearance-tools">
        <section>
          <div className="flex items-center justify-between">
            <h2 className="app-label">Preview</h2>
            <span aria-live="polite" className="app-caption">{preview.name} · {preview.isDark?'dark':'light'}</span>
          </div>
          <article style={sampleStyle} className="card sample-entry" aria-label="Preview of a journal entry card">
            <div className="flex items-center justify-between gap-2">
              <span className="app-caption">Today · 7:15 AM</span><span className="entry-badge">Text</span>
            </div>
            <h3 className="serif">Morning pages before the rush</h3>
            <p>Woke up before the alarm for once. Sat by the window with coffee and wrote.</p>
          </article>
          {preview.id !== theme.id && <button type="button" className="app-back"
            onClick={()=>update({follow:false,theme:preview.id})}>
            Use {preview.name} now and turn off Match system
          </button>}
        </section>
        <div>
          <div className="flex items-center justify-between">
            <label htmlFor="text-step" className="app-label">Text size</label>
            <span className="app-caption">{sizes[prefs.step-1]}</span>
          </div>
          <div className="flex items-center gap-3 serif">
            <span className="text-sm" aria-hidden="true">A</span>
            <input id="text-step" type="range" min={1} max={5} step={1} value={prefs.step}
              aria-valuetext={sizes[prefs.step-1]} onChange={e=>update({step:Number(e.target.value)})}/>
            <span className="text-2xl" aria-hidden="true">A</span>
          </div>
        </div>
        <Choices field="density" values={['compact','default','comfortable']}/>
        <Choices field="corners" values={['square','default','soft']}/>
        <button type="button" className="app-back" onClick={()=>{setChoice(undefined); update(defaults)}}>
          <RotateCcw size={15}/>Reset to Argo defaults
        </button>
      </div>
    </div>
  </div>
}
