'use client'

import { useState } from 'react'
import { markdownPath, encodeMarkdown, convertSnapshot, plaintextSink, utf8, stageMarkdown, restoreMarkdown, sha256Hex, type ObjectStore } from '@argo/vault'
import { vaultRoute } from '@/lib/data/runtime'
import { doc, getDocFromServer } from 'firebase/firestore'
import { auth, db } from '@/lib/firebase'

type DirectoryPicker = Window & { showDirectoryPicker?: (options: {mode: 'readwrite'}) => Promise<FileSystemDirectoryHandle> }

export default function VaultExport() {
  const [busy, setBusy] = useState(false)
  const [message, setMessage] = useState('')
  async function save(encrypted: boolean) {
    const picker = (window as DirectoryPicker).showDirectoryPicker
    if (!picker) return setMessage('Open Settings in desktop Chrome or Edge to save a folder.')
    const uid = auth.currentUser?.uid
    setBusy(true)
    setMessage('Choose a private folder.')
    try {
      const parent = await picker.call(window, { mode: 'readwrite' })
      await vaultRoute(async s => {
        const guard = () => {
          if (!uid || uid !== s.uid || auth.currentUser?.uid !== uid) throw new Error('Account changed')
          s.dek()
        }
        guard()
        await s.start()
        if (s.engine.fileMode || s.engine.status.pending) throw new Error('Unavailable')
        const snap = await s.engine.head(true)
        async function reconcile() {
          const a = await s.catalog.getAccount()
          guard()
          if (a.backend !== 'vault' || a.fileMode || a.vaultId !== snap.header.vaultId ||
              a.storageGeneration !== snap.storageGeneration || a.headRevision !== snap.revision ||
              a.headManifestSha256 !== (snap.pointer?.manifestSha256 ?? null) || (await s.pending.list()).length)
            throw new Error('Snapshot changed')
        }
        await reconcile()
        const user = auth.currentUser
        if (!user || user.uid !== s.uid) throw new Error('Account changed')
        const account: Record<string, unknown> = {
          uid: user.uid, email: user.email, displayName: user.displayName,
          emailVerified: user.emailVerified, created: user.metadata.creationTime,
          signInProviders: user.providerData.map(p => p.providerId),
        }
        // Only account fields exposed to this owner. Do not serialize the auth session.
        const profile = await getDocFromServer(doc(db, 'users', s.uid))
        guard()
        for (const field of ['displayName', 'timezone', 'stats', 'storage', 'voiceCredits',
          'totalMinutesInApp', 'consent', 'entitlement']) {
          const value = profile.get(field)
          if (value !== undefined) account[field] = value
        }
        const favorites = await fetch('/api/personas/favorites', {
          headers: { authorization: 'Bearer ' + await user.getIdToken() }, cache: 'no-store',
        })
        if (!favorites.ok) throw new Error('Favorites unavailable')
        account.visiblePersonaFavorites = (await favorites.json()).ids
        guard()
        const root = await parent.getDirectoryHandle('Argo-' + crypto.randomUUID(), { create: true })
        let n = 0
        async function write(path: string, bytes: Uint8Array) {
          guard()
          const parts = path.split('/')
          let dir = root
          for (const part of parts.slice(0, -1)) dir = await dir.getDirectoryHandle(part, { create: true })
          const file = await dir.getFileHandle(parts[parts.length - 1], { create: true })
          const output = await file.createWritable()
          try {
            guard()
            await output.write(new Uint8Array(bytes))
            await output.close()
          } catch (error) { await output.abort().catch(() => {}); throw error }
          setMessage('Saved ' + (++n) + ' files…')
        }
        const written = new Set<string>()
        const target: ObjectStore = {
          async put(path, bytes, condition) {
            if (condition?.ifNoneMatch !== '*' || written.has(path)) throw new Error('Duplicate object')
            await write(path, bytes)
            written.add(path)
            return { etag: await sha256Hex(bytes) }
          },
          async get(path) {
            guard()
            if (!written.has(path)) return null
            const parts = path.split('/')
            let dir = root
            for (const part of parts.slice(0, -1)) dir = await dir.getDirectoryHandle(part)
            const handle = await dir.getFileHandle(parts[parts.length - 1])
            const bytes = new Uint8Array(await (await handle.getFile()).arrayBuffer())
            return { bytes, etag: await sha256Hex(bytes) }
          },
          async list(prefix) { return [...written].filter(path => path.startsWith(prefix)).sort() },
        }
        if (encrypted && !snap.header.keySlots.recovery) throw new Error('Missing recovery slot')
        const missing = new Set<string>()
        const counts = encrypted
          ? await stageMarkdown(s.store, s.dek(), snap, target, account, missing)
          : await convertSnapshot(s.store, s.dek(), snap, plaintextSink(write), account, missing)
        if (encrypted) await restoreMarkdown(target, s.dek(), s.vaultId, async () => { guard() })
        await reconcile()
        if (encrypted) await write('vault/markdown/v1/header', utf8(JSON.stringify(snap.header)))
        else if (missing.size) {
          await write('missing-media.json', utf8(JSON.stringify([...missing])))
          await write('PARTIAL.json', utf8(JSON.stringify({ revision: snap.revision, counts, missingLegacyMedia: missing.size })))
        } else await write('COMPLETE.json', utf8(JSON.stringify({ revision: snap.revision, counts })))
        setMessage('Exported ' + counts.entries + ' entries, ' + counts.conversations + ' conversations and ' + counts.media + ' media references.' +
          (missing.size ? ' Skipped ' + missing.size + ' missing legacy files. See the recovery records.' : ''))
      }, async journal => {
        if (encrypted) {
          setMessage('This journal supports readable Markdown export only.')
          return
        }
        const files = journal.files
        const check = async () => {
          if (!uid || auth.currentUser?.uid !== uid || journal.uid !== uid || (await files.pending()).length) throw new Error('Check sync')
          files.key()
        }
        await check()
        const heads = await files.refresh()
        const root = await parent.getDirectoryHandle('Argo-' + crypto.randomUUID(), { create: true })
        const paths = new Set<string>()
        async function write(path: string, bytes: Uint8Array) {
          await check()
          if (paths.has(path.toLowerCase())) throw new Error('Duplicate path')
          paths.add(path.toLowerCase())
          const parts = path.split('/')
          let dir = root
          for (const part of parts.slice(0, -1)) dir = await dir.getDirectoryHandle(part, { create: true })
          const f = await dir.getFileHandle(parts[parts.length - 1], { create: true })
          const stream = await f.createWritable()
          try { await stream.write(new Blob([new Uint8Array(bytes)])); await stream.close() }
          catch (e) { await stream.abort().catch(() => {}); throw e }
          setMessage('Saved ' + paths.size + ' files…')
        }
        const counts = { entries: 0, conversations: 0, media: 0, messages: 0 }
        for (const { document } of heads) {
          if (!document) continue
          for (const asset of document.assets) {
            if (paths.has(markdownPath(asset))) continue
            await write(markdownPath(asset), await files.download(asset))
            counts.media++
          }
          if (document.kind === 'entry') counts.entries++
          else { counts.conversations++; counts.messages += document.messages.length }
          await write(markdownPath(document), utf8(encodeMarkdown(document)))
        }
        const versions = heads.map(h => [h.kind, h.id, h.etag].join(':')).sort()
        const end = (await files.refresh()).map(h => [h.kind, h.id, h.etag].join(':')).sort()
        if (JSON.stringify(versions) !== JSON.stringify(end)) throw new Error('Journal changed')
        await write('COMPLETE.json', utf8(JSON.stringify({ format: 'argo-md/1', counts, versions })))
        setMessage('Exported ' + counts.entries + ' entries, ' + counts.conversations + ' conversations and ' + counts.media + ' assets.')
      })
    } catch (e) {
      setMessage(e instanceof DOMException && e.name === 'AbortError' ? 'Cancelled.' :
        'Export incomplete. Discard the partial folder, unlock your journal and let sync finish before retrying.')
    } finally { setBusy(false) }
  }
  return <section className="card grid gap-2 p-4">
    <h2 className="serif font-semibold">Export journal vault</h2>
    <p>Save entries, conversations, media, vault records and account details in a new folder. Keep your recovery code to open an encrypted backup with Argo Vault Reader.</p>
    <button className="rounded border p-2" onClick={() => save(true)} disabled={busy}>Save encrypted backup</button>
    <p>Missing legacy files are listed in the export. To make a ZIP, compress the saved folder.</p>
    <p>Anyone with access to a readable copy can open your journal.</p>
    <button className="rounded border p-2" onClick={() => save(false)} disabled={busy}>Save readable Markdown</button>
    <p role="status">{message}</p>
  </section>
}
