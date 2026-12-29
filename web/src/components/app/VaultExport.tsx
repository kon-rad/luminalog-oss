'use client'

import { useState } from 'react'
import { convertSnapshot, plaintextSink, utf8, stageMarkdown, restoreMarkdown, sha256Hex, type ObjectStore } from '@argo/vault'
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
        const counts = encrypted
          ? await stageMarkdown(s.store, s.dek(), snap, target, account)
          : await convertSnapshot(s.store, s.dek(), snap, plaintextSink(write), account)
        if (encrypted) await restoreMarkdown(target, s.dek(), s.vaultId, async () => { guard() })
        await reconcile()
        if (encrypted) await write('vault/markdown/v1/header', utf8(JSON.stringify(snap.header)))
        else await write('COMPLETE.json', utf8(JSON.stringify({ revision: snap.revision, counts })))
        setMessage('Exported ' + counts.entries + ' entries, ' + counts.conversations + ' conversations and ' + counts.media + ' media references.')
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
    <p>Anyone with access to a readable copy can open your journal.</p>
    <button className="rounded border p-2" onClick={() => save(false)} disabled={busy}>Save readable Markdown</button>
    <p role="status">{message}</p>
  </section>
}
