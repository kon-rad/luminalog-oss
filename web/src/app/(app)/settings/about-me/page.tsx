'use client'

import { useEffect, useState } from 'react'
import Link from 'next/link'
import { getCachedDEK } from '@/lib/crypto/dek'
import { openFieldSafe } from '@/lib/crypto/envelope'
import { useSession } from '@/lib/session/session-context'
import { compactProfile, headings, portrait, type ProfileFact } from '@/lib/ai/aboutMe'
import { correctFact, watchFacts } from '@/lib/data/aboutMe'

export default function AboutMe() {
  const { uid, keyState, profile } = useSession()
  if (!uid || keyState.kind !== 'unlocked') return <p>Unlock your journal to view your profile.</p>
  return <Portrait key={uid} uid={uid} details={profile?.profileDetails} biography={profile?.biography ?? ''} />
}

function Portrait({ uid, biography, details }: { uid: string; biography: string; details: unknown }) {
  const [fields, setFields] = useState<string[]>([])
  useEffect(() => {
    const key = getCachedDEK()
    setFields([])
    if (!key || !details || typeof details !== 'object') return
    let active = true
    const labels = { goals: 'Goals', work: 'Work', location: 'Location', hobbies: 'Hobbies', dailyHabits: 'Daily habits' }
    void Promise.all(Object.entries(labels).map(async ([field, label]) => {
      const text = await openFieldSafe(key, (details as Record<string, unknown>)[field], 'users.profileDetails.' + field)
      return text ? label + ': ' + text : ''
    })).then(values => { if (active && key === getCachedDEK()) setFields(values.filter(Boolean)) })
    return () => { active = false }
  }, [details])
  const [facts, setFacts] = useState<ProfileFact[] | null>(null)
  const [error, setError] = useState('')
  const [revision, refresh] = useState(0)
  const [editing, edit] = useState<ProfileFact | null>(null)
  const [draft, setDraft] = useState('')
  const [saving, setSaving] = useState(false)

  useEffect(() => {
    setError('')
    return watchFacts(uid, setFacts, () => {
      setFacts(null)
      setError('Could not load your memories.')
    })
  }, [uid, revision])

  async function save(fact: ProfileFact, end: boolean) {
    if (end && !window.confirm('Mark this as no longer true in Memory?')) return
    setSaving(true)
    try {
      await correctFact(uid, fact, draft, end)
      edit(null)
      setFacts(null)
      refresh(v => v + 1)
    } catch {
      setError('Could not save. Refresh to check for changes before editing again.')
    } finally {
      setSaving(false)
    }
  }

  const selected = portrait(facts ?? [])
  const openings = new Set(compactProfile(facts ?? []).map(f => f.id))
  return (
    <main className="flex flex-col gap-5">
      <Link href="/settings">‹ Settings</Link>
      <h1 className="serif text-3xl font-semibold">About me</h1>
      <p>Based on saved Memory. Open a statement to see sources or correct it everywhere in Memory. Starred facts go into regular chats and calls.</p>
      {biography && <section className="card p-4"><h2 className="font-semibold">My biography</h2><p>{biography}</p></section>}
      {fields.length > 0 && <section className="card p-4">
        <h2 className="font-semibold">From my profile</h2>
        {fields.map(field => <p key={field}>{field}</p>)}
      </section>}
      {error && <p role="alert">{error}</p>}
      {!facts && !error && <p>Loading memories…</p>}
      {facts && !selected.length && <p>No current facts yet. Add one in Memory on iPhone.</p>}
      {Object.entries({ ...headings, other: 'Other' }).map(([category, title]) => {
        const rows = selected.filter(f => f.category === category)
        if (!rows.length) return null
        return <section key={category} className="card flex flex-col gap-3 p-4">
          <h2 className="serif text-xl font-semibold">{title}</h2>
          {rows.map(f => <details key={f.id}>
            <summary className="cursor-pointer break-words">{f.statement} {openings.has(f.id) && <span aria-label="Included in regular chats and calls">★</span>}</summary>
            <div className="flex flex-col gap-3 py-3">
              {f.evidence.map((ref, i) => {
                const [, kind, id] = /^(?:(journal|chat|call|lifeStory):)?(.+)$/.exec(ref) ?? []
                if (!id || id === '.' || id === '..') return null
                const journal = !kind || kind === 'journal'
                return <Link key={i} prefetch={false} href={'/' + (journal ? 'journal' : 'chats') + '/' + encodeURIComponent(id)}>
                  {journal ? 'Journal' : kind === 'lifeStory' ? 'Life Story' : kind === 'call' ? 'Call' : 'Chat'} · Source {i + 1}
                </Link>
              })}
              {editing?.id === f.id ? <>
                <textarea className="rounded border bg-transparent p-2" aria-label="Correct this fact" value={draft} onChange={e => setDraft(e.target.value)} />
                <button disabled={!draft.trim() || saving} onClick={() => save(editing, false)}>Save correction</button>
                <button disabled={saving} onClick={() => edit(null)}>Cancel</button>
              </> : <>
                <button disabled={saving || editing !== null} onClick={() => { edit(f); setDraft(f.statement) }}>Edit</button>
                <button disabled={saving || editing !== null} onClick={() => save(f, true)}>No longer true</button>
              </>}
            </div>
          </details>)}
        </section>
      })}
      <button disabled={saving} onClick={() => { edit(null); refresh(v => v + 1) }}>Refresh</button>
    </main>
  )
}
