'use client'

import { unpackDocument, documentExtensions } from '@argo/vault'
import Link from 'next/link'
import { useState } from 'react'
import { vaultRoute } from '@/lib/data/runtime'
import { connectEntry, connectionOptions } from '@/lib/vault/repo/journals'
import { fetchMedia } from '@/lib/vault/repo/media'

export default function JournalConnections({ id }: { id: string }) {
  const [data, setData] = useState<Awaited<ReturnType<typeof connectionOptions>>>()
  const [busy, setBusy] = useState(false)
  const [message, setMessage] = useState('')
  const [search, setSearch] = useState('')
  const [selected, setSelected] = useState<string[]>([])
  async function run(fn: () => Promise<void>) {
    setBusy(true)
    setMessage('')
    try { await fn() }
    catch { setMessage('Could not finish. Check your connection and unlock your journal before retrying.') }
    finally { setBusy(false) }
  }
  async function refresh() {
    setData(await vaultRoute(s => connectionOptions(s, id), m => m.connections(id)))
  }
  return <details className="card p-4" onToggle={e => {
    if (e.currentTarget.open && !busy) void run(refresh)
  }}>
    <summary className="cursor-pointer font-semibold">Linked entries and media</summary>
    {data && <form className="mt-3 grid gap-3" onSubmit={e => {
      e.preventDefault()
      const form = e.currentTarget
      const files = Array.from((form.elements.namedItem('media') as HTMLInputElement).files ?? [])
      if (!files.length && !selected.length) {
        setMessage('Select an entry or choose a file first.')
        return
      }
      void run(async () => {
        await vaultRoute(s => connectEntry(s, id, selected, files), m => m.connect(id, selected, files))
        form.reset()
        setSelected([])
        setSearch('')
        setMessage('Saved on this device. Sync may still be pending.')
        await refresh()
      })
    }}>
      {data.options.filter(o => o.linked).map(o =>
        <Link className="underline" key={o.id} href={'/journal/' + encodeURIComponent(o.id)}>{o.title}</Link>)}
      {data.files.map(f => <button key={f.ref} disabled={busy} type="button" className="text-left underline"
        onClick={() => void run(async () => {
          const bytes = await vaultRoute(s => fetchMedia(s, f.ref), m => m.download(id, f.ref))
          const file = f.kind === 'document' ? unpackDocument(bytes) : { name: f.name, data: bytes }
          const url = URL.createObjectURL(new Blob([new Uint8Array(file.data)], { type: 'application/octet-stream' }))
          const a = document.createElement('a')
          a.href = url
          a.download = file.name
          a.click()
          setTimeout(() => URL.revokeObjectURL(url), 30000)
        })}>Download {f.name}</button>)}
      <input className="rounded border bg-transparent p-2" placeholder="Find an entry by title" aria-label="Find an entry"
        value={search} onChange={e => setSearch(e.target.value)} />
      <div className="grid max-h-48 gap-2 overflow-auto">
        {data.options.filter(o => !o.linked && o.title.toLowerCase().includes(search.toLowerCase())).map(o =>
          <label key={o.id}><input type="checkbox" checked={selected.includes(o.id)} disabled={busy}
            onChange={e => setSelected(e.target.checked ? [...selected, o.id] : selected.filter(v => v !== o.id))} /> {o.title}</label>)}
      </div>
      <label>Add photos, audio, videos or documents
        <input name="media" className="block w-full" multiple type="file" disabled={busy} accept={['image/*', 'audio/*', 'video/*', ...documentExtensions.map(ext => '.' + ext)].join(',')} />
      </label>
      <button disabled={busy} className="rounded border p-2">Save links and files</button>
    </form>}
    <p role="status">{busy ? 'Working…' : message}</p>
  </details>
}
