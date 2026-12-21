'use client'

import Link from 'next/link'
import { useRouter } from 'next/navigation'
import { useEffect, useState } from 'react'
import { apiGet } from '@/lib/api/client'
import { route } from '@/lib/data/runtime'
import { useSession } from '@/lib/session/session-context'
import { createChat, streamChats, loadMoreChats, deleteChat } from '@/lib/vault/repo/chats'
import type { Chat, ChatKind } from '@/lib/firestore/models'

interface Profile {
  id: string
  name: string
  kind: string
  tagline: string
  description: string
  openingLine: string
  tags: string[]
  avatarURL?: string
  images: string[]
}

export default function Page() {
  const { uid } = useSession()
  return uid ? <Directory uid={uid} key={uid} /> : null
}

function Directory({ uid }: { uid: string }) {
  const router = useRouter()
  const [people, setPeople] = useState<Profile[]>()
  const [history, setHistory] = useState<Chat[]>([])
  const [query, setQuery] = useState('')
  const [filter, setFilter] = useState('All')
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState('')
  const [retry, setRetry] = useState(0)
  const [more, setMore] = useState(true)
  const [remove, setRemove] = useState('')
  async function vault() {
    const session = await route(() => null, s => s)
    if (!session || session.disposed || session.uid !== uid) throw new Error('Vault unavailable')
    return session
  }

  useEffect(() => {
    let active = true
    let unsubscribe: (() => void) | undefined
    setError('')
    void route(() => null, s => s).then(async session => {
      if (!active) return
      if (!session || session.uid !== uid) {
        setError('Companions require a portable vault account.')
        return
      }
      unsubscribe = streamChats(session, uid, rows => {
        if (active) setHistory(rows.filter(c => c.personaId && c.userId === uid))
      }, () => { if (active) setError('Couldn’t load conversation history.') })
      const cards = await apiGet<Profile[]>('/api/personas/companions')
      if (!Array.isArray(cards)) throw new Error('Directory unavailable')
      if (active) setPeople(cards)
    }).catch(() => { if (active) setError('Couldn’t load companions. Check your connection and unlock your vault.') })
    return () => { active = false; unsubscribe?.() }
  }, [retry, uid])

  async function start(person: Profile, kind: ChatKind) {
    if (busy) return
    setBusy(true)
    setError('')
    try {
      const session = await vault()
      const id = await createChat(session, { kind, title: person.name, personaId: person.id })
      if (!session.disposed) router.push('/chats/companions/' + encodeURIComponent(id))
    } catch {
      setError('Couldn’t start this conversation. Please try again.')
      setBusy(false)
    }
  }

  const matches = people?.filter(p =>
    (filter === 'All' || (filter === 'Historical' ? p.kind === 'historical' : p.kind === 'original')) &&
    [p.name, p.tagline, p.description, ...p.tags].join(' ').toLocaleLowerCase().includes(query.trim().toLocaleLowerCase()))

  return <main className="flex flex-col gap-4 pb-24">
    <Link href="/chats" className="text-sm text-[var(--accentDeep)]">← Chats</Link>
    <h1 className="serif text-[26px] font-semibold">Companions</h1>
    <p className="text-sm text-[var(--text2)]">Meet fictional companions and AI portrayals of historical figures. Each conversation starts without your journal, biography or memories.</p>
    {error && <div role="alert">{error} <button className="underline" onClick={() => setRetry(r => r + 1)}>Retry</button></div>}
    <details className="card p-4">
      <summary className="cursor-pointer font-medium">Your conversations</summary>
      {!history.length && <p className="mt-3 text-sm">No companion chats in this part of your history.</p>}
      {history.map(c => <div className="flex items-center justify-between gap-3 py-2" key={c.id}>
        <Link className="flex-1 py-2" href={'/chats/companions/' + encodeURIComponent(c.id)}>
          {c.title} · {c.kind === 'voice' ? 'Call' : 'Chat'} · {c.lastMessageAt.toLocaleDateString()}
        </Link>
        {remove === c.id ? <>
          <button className="text-[var(--danger)]" onClick={() => void vault().then(s => deleteChat(s, c.id))
            .catch(() => setError('Couldn’t delete conversation.'))}>Confirm delete</button>
          <button onClick={() => setRemove('')}>Cancel</button>
        </> : <button onClick={() => setRemove(c.id)}>Delete</button>}
      </div>)}
      {more && <button className="min-h-11 underline" onClick={() => void vault().then(s => setMore(loadMoreChats(s)))
        .catch(() => setError('Couldn’t load older conversations.'))}>Load older conversations</button>}
    </details>
    <input type="search" aria-label="Search companions" placeholder="Name, place or interest" value={query}
      onChange={e => setQuery(e.target.value)} className="card min-h-11 p-3" />
    <div className="flex flex-wrap gap-2">{['All', 'Fictional', 'Historical'].map(label =>
      <button className="min-h-11 rounded-full border border-[var(--hairline)] px-4 aria-pressed:bg-[var(--accentSoft)]"
        key={label} aria-pressed={label === filter} onClick={() => setFilter(label)}>{label}</button>)}</div>
    {!people && !error && <p role="status">Loading companions…</p>}
    {matches?.length === 0 && <p>No companions found. Try a different place or interest.</p>}
    {matches?.map(p => <details className="card p-4" key={p.id}>
      <summary className="cursor-pointer">
        <span className="serif text-lg font-semibold">{p.name}</span>
        <span className="ml-2 text-xs text-[var(--text2)]">{p.kind === 'historical' ? 'Historical portrayal' : 'Fictional'}</span>
        <span className="mt-1 block text-sm text-[var(--text2)]">{p.tagline}</span>
      </summary>
      <div className="mt-4 flex flex-col gap-3">
        <div className="flex gap-2 overflow-x-auto">
          {[...new Set([p.avatarURL, ...p.images])].map(url => url && <img key={url} alt={p.name}
            className="h-32 w-32 rounded-lg object-cover" loading="lazy" referrerPolicy="no-referrer" src={url} />)}
        </div>
        <p>{p.description}</p>
        <p className="serif italic">“{p.openingLine}”</p>
        <p className="text-sm text-[var(--text2)]">Calls use browser speech services, which may process audio and replies online.</p>
        <div className="flex gap-3">
          {(['text', 'voice'] as const).map(kind => <button key={kind} disabled={busy} onClick={() => void start(p, kind)}
            className="min-h-11 rounded-lg bg-[var(--accentSoft)] px-5 font-medium text-[var(--accentDeep)] disabled:opacity-50">
            {kind === 'text' ? 'Chat' : 'Call'}
          </button>)}
        </div>
      </div>
    </details>)}
  </main>
}
