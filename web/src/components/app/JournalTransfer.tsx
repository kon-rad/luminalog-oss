'use client'

import { useRef, useState } from 'react'
import { verifyReadable, type ReadableJournal, type ReadableSource } from '@argo/vault'
import { vaultRoute } from '@/lib/data/runtime'
import { auth } from '@/lib/firebase'
import { importReadable } from '@/lib/vault/repo/importReadable'
import VaultExport from './VaultExport'

function fromFiles(files: File[]): ReadableSource {
  const handles = new Map<string, File>()
  const root = files[0]?.webkitRelativePath.split('/')[0]
  for (const f of files) {
    const [folder, ...parts] = f.webkitRelativePath.split('/')
    if (!root || folder !== root || !parts.length) throw new Error('Choose a single folder')
    if (parts[0] === '__MACOSX' || f.name === '.DS_Store' || f.name.startsWith('._')) continue
    const path = parts.join('/')
    if (handles.has(path)) throw new Error('Duplicate file')
    handles.set(path, f)
  }
  return { paths: [...handles.keys()], async read(path) {
    const file = handles.get(path)
    if (!file) throw new Error('Missing file')
    return new Uint8Array(await file.arrayBuffer())
  } }
}

export default function JournalTransfer() {
  const input = useRef<HTMLInputElement>(null)
  const [busy, setBusy] = useState(false)
  const [preview, setPreview] = useState<{ source: ReadableSource; journal: ReadableJournal; uid: string }>()
  const [message, setMessage] = useState('')
  async function inspect(files: File[]) {
    setBusy(true)
    setPreview(undefined)
    setMessage('Checking Markdown and file counts…')
    try {
      const uid = auth.currentUser?.uid
      const source = fromFiles(files)
      const journal = await verifyReadable(source, setMessage)
      if (!uid || auth.currentUser?.uid !== uid) throw new Error('Account changed')
      setPreview({ source, journal, uid })
      setMessage('Checked locally. ' + journal.entries + ' entries, ' + journal.conversations + ' conversations, ' +
        journal.messages + ' messages, ' + journal.assets.size + ' assets, ' + journal.records.length + ' other records. ' +
        (journal.missing.length ? journal.missing.length + ' missing legacy files cannot be restored.' : 'No reported omissions.'))
    } catch {
      setMessage('Check failed. Select the extracted folder containing COMPLETE.json or PARTIAL.json. Check for missing or changed files.')
    } finally { setBusy(false) }
  }
  async function restore() {
    if (!preview || busy) return
    const { source, journal, uid } = preview
    const guard = () => {
      if (auth.currentUser?.uid !== uid) throw new Error('Account changed')
    }
    if (!window.confirm('Import into the journal for ' + (auth.currentUser?.email ?? 'this account') + '? ' +
      (journal.missing.length ? 'Skip ' + journal.missing.length + ' unavailable legacy files. ' : '') +
      'Import only a trusted export. Keep this tab open and do not edit the journal until it finishes.')) return
    setBusy(true)
    setMessage('Checking the destination…')
    try {
      await vaultRoute(async session => {
        if (session.uid !== uid) throw new Error('Account changed')
        await importReadable(session,source,journal,guard,setMessage, (entries, chats, retained) => {
          guard()
          return window.confirm('This account already has ' + entries + ' entries and ' + chats +
            ' conversations. Keep its existing records and add the export? ' +
            (retained ? retained + ' matching profile or preferences records will stay unchanged.' : ''))
        })
        guard()
      })
      setMessage('Import verified. Reload the journal and check a conversation and attachment.')
    } catch (e) {
      setMessage(e instanceof Error && e.message === 'cancelled' ? 'Cancelled before saving.' :
        e instanceof Error && e.message === 'collision' ? 'Stopped before saving. An imported ID already exists in this journal.' :
        'Import unconfirmed. Check sync and the destination before retrying. Some batches may have saved. Keep your original export.')
    } finally { setPreview(undefined); setBusy(false) }
  }
  return <div id="transfer" className="grid gap-3 scroll-mt-24">
    <VaultExport blocked={busy} />
    <section className="card grid gap-3 p-4">
      <h2 className="serif font-semibold">Verify or import a journal</h2>
      <p>Unzip a readable export first. Choose the folder with the receipt. The check runs on this device and does not upload your files.</p>
      <input hidden ref={input} type="file" multiple {...{ webkitdirectory: '' }}
        onChange={event => {
          const files = Array.from(event.target.files ?? [])
          event.target.value = ''
          if (files.length) void inspect(files)
        }} />
      <button className="rounded border p-2" disabled={busy} onClick={() => input.current?.click()}>Check export folder</button>
      <p role="status">{message}</p>
      {preview && !busy && <>
        <p>Import requires an unlocked vault. Existing records are preserved. Data is encrypted again with the destination key. Login, billing and deleted items stay separate.</p>
        <button className="rounded border p-2" onClick={restore}>Import into journal</button>
      </>}
      <a className="underline" href="/docs/journal-storage">Storage protocol and transfer guide</a>
    </section>
  </div>
}
