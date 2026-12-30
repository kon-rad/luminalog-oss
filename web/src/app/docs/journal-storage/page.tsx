import Link from 'next/link'
import type { Metadata } from 'next'

export const metadata: Metadata = {
  title: 'Journal storage and transfer guide | Argo',
  description: 'Verify an Argo export, restore a journal, or connect an encrypted Markdown store.',
}
const repo = 'https://github.com/kon-rad/luminalog-oss/tree/main/packages/argo-vault'
const sample = `import { MarkdownVault, markdownLink } from '@argo/vault'

// store is already scoped to the signed-in owner.
const vault = new MarkdownVault(store, unlockedKey, vaultId)
const photo = await vault.upload('lake.jpg', 'image/jpeg', bytes)
const now = Date.now()
const entry = {
  kind: 'entry' as const, id: crypto.randomUUID(),
  title: 'At the lake', createdAtMs: now, updatedAtMs: now,
  assets: [photo], body: markdownLink(photo, 'Lake photo')
}
const base = await vault.save(entry)
await vault.save({ ...entry, title: 'Morning at the lake',
  updatedAtMs: Date.now() }, base)`

export default function Guide() {
  return <main className="min-h-screen bg-[#f8f6f0] text-[#21342f]">
    <article className="mx-auto max-w-3xl px-6 py-12 leading-7 sm:py-20 [&_a]:underline [&_a]:underline-offset-4 [&_h2]:mt-12 [&_h2]:mb-4 [&_h2]:text-2xl [&_h2]:font-semibold [&_p]:my-4 [&_li]:mb-3">
      <nav className="flex flex-wrap justify-between gap-4 text-sm"><Link href="/">Argo Journal</Link><Link href="/settings#transfer">Open journal transfer ↗</Link></nav>
      <header className="mt-14 border-b border-[#21342f]/20 pb-6">
        <span className="font-mono text-sm">STORAGE GUIDE / argo-md/1</span>
        <h1 className="mt-4 font-serif text-5xl leading-tight">Take your journal with you</h1>
        <p>Each entry and each complete conversation has its own Markdown file. Photos, videos, voice recordings and documents travel alongside the text. Export requires an unlocked account and no subscription.</p>
        <nav className="flex flex-wrap gap-5 text-sm"><a href="#export">Export</a><a href="#check">Verify</a><a href="#import">Import</a><a href="#implement">Build a backend</a><a href="/docs/journal-storage/SKILL.md">Agent skill</a></nav>
      </header>
      <h2 id="export">1. Make a readable copy</h2>
      <p><strong>iPhone</strong> · In Settings → Storage, tap Export Markdown and media → Create ZIP. Keep the screen open. Tap Share or Save to Files and choose a private location. Transfer the ZIP to your computer and extract it once.</p>
      <p><strong>Web</strong> · In desktop Chrome or Edge, open <Link href="/settings#transfer">Settings → Export journal vault</Link>. Choose Save readable Markdown and a private folder. Compress the resulting Argo folder if you want a ZIP.</p>
      <aside className="rounded-2xl bg-[#e6ede7] px-5 py-1"><p>Anyone with this copy can read your journal. Keep the original account and a protected backup. Prepare Markdown migration creates an encrypted cloud copy. It does not create a ZIP or switch the active storage format.</p></aside>
      <h2 id="check">2. Inspect the folder</h2>
      <pre className="overflow-auto rounded-xl bg-[#19332e] p-5 text-sm text-[#f3f5ec]">{`Argo/
  entries/<id>.md
  conversations/<id>.md
  assets/<digest>
  records.json
  COMPLETE.json or PARTIAL.json`}</pre>
      <p>Open the receipt and compare counts. A partial receipt comes with missing-media.json listing unavailable legacy references. Keep that list. A folder without either receipt is incomplete. Some native exports omit records.json.</p>
      <p>In Settings, choose Check export folder and select the directory containing the receipt. The browser checks filenames, counts, Markdown framing and asset lengths and hashes locally. It cannot establish authorship or detect every change to text. Only import a copy you trust.</p>
      <h2 id="import">3. Restore into an empty account</h2>
      <ol className="list-decimal pl-5">
        <li>Use a separate browser profile. Sign in to the destination, finish vault setup, save its recovery code privately and unlock it. If prompted, finish key setup on iPhone. If the account does not have an empty vault yet, stop before importing. Leave the journal empty.</li>
        <li>Open <Link href="/settings#transfer">Settings</Link>, check the extracted folder again, then select Import into journal. Verify the destination identity and omissions before confirming.</li>
        <li>Leave the tab open. The browser encrypts available files under the destination key and commits records in batches. If interrupted, inspect sync and any partial batches before retrying. If the destination has records, review the additional confirmation. The importer keeps existing profile and preference records and refuses other ID conflicts before saving.</li>
        <li>Reload, open an old and a recent entry, play a video, inspect a personal chat and an entry-linked chat, and search for a distinctive phrase. Export again and compare counts and asset hashes. Keep the original until all checks pass.</li>
      </ol>
      <p>The web importer targets a provisioned Argo segment vault. It restores readable Argo exports, including available attachments and supported related records. It excludes billing, credentials, deleted items and revision history. The encrypted backup has a separate recovery workflow. The iPhone app provides ZIP export. Use the web app for import.</p>
      <h2 id="implement">Build an encrypted Markdown backend</h2>
      <p>Use the <a href={repo}>TypeScript package in the source checkout</a> and the <a href={repo + '/spec/markdown-v1.md'}>wire specification</a>. The package is private to the monorepo. The following example assumes a configured ObjectStore, unlocked CryptoKey, authenticated vault ID and image bytes.</p>
      <pre className="overflow-auto rounded-xl bg-[#19332e] p-5 text-sm text-[#f3f5ec]">{sample}</pre>
      <p>Use encodeMarkdown and decodeMarkdown for UTF-8 framing and ordered message markers. Use one stable ID per entry, conversation and turn. Preserve metadata, timestamps and message order. In a readable folder the digest identifies plaintext bytes. In the native store it identifies encrypted LLM1 bytes.</p>
      <ul className="list-disc pl-5">
        <li>Implement <a href={repo + '/src/store.ts'}>ObjectStore</a> with get, conditional put and sorted, paginated list. Bind a private bucket prefix to the authenticated owner on the server. Keep credentials off clients. Return null only for missing objects.</li>
        <li>Store encrypted heads under vault/markdown/v1/documents/ followed by the SHA-256 of the logical path. Store immutable encrypted media under vault/markdown/v1/assets/ followed by its ciphertext digest. Verify media before publishing a head.</li>
        <li>Use If-None-Match * on creation and If-Match with the original ETag on edits. Map failed conditions to PreconditionFailedError. Reconcile conflicts with the user. Preserve tombstones. Index owner, generation, address, revision, ETag and deletion state in Postgres. Keep titles and transcripts private.</li>
        <li>For a new isolated backend, call importMarkdownFolder(source, store, key, vaultId) with relative paths and a read(path) function returning bytes. Reopen with MarkdownVault.sync(), verify the restored data and persist key recovery separately before publishing.</li>
      </ul>
      <p>A custom backend runs through your own adapter. Hosted account storage changes require explicit capability negotiation, compatible clients and verified recovery. Copying an export into a bucket does not activate it.</p>
      <p><a href="/docs/journal-storage/SKILL.md">Download the agent conversion skill</a> · <a href={repo + '/scripts/verify-readable.ts'}>Local verifier</a></p>
    </article>
  </main>
}
