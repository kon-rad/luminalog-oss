import { execFile } from 'node:child_process'
import { existsSync } from 'node:fs'
import { cp, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { promisify } from 'node:util'
import { afterAll, beforeAll, describe, expect, it } from 'vitest'
import {
  allMediaRefs,
  conversationMessages,
  decryptLLM1,
  isChunkMap,
  isGeneric,
  listConversations,
  listEntries,
  liveRecords,
  mediaRefs,
  openEntry,
  openFields,
  openGeneric,
  openMessage,
  readHeader,
  readVault,
  sha256Hex,
  tombstones,
  unlockWithRecoveryCode,
  verifyVault,
  type VaultSnapshot,
} from '../src/index.ts'
import { DirectoryObjectStore, exportVault, runCli } from '../src/node/index.ts'
import { buildFixtures } from '../scripts/generate-fixtures.ts'
import { FIXTURES, PACKAGE_ROOT, walk } from './helpers.ts'

const run = promisify(execFile)
const expected = JSON.parse(await readFile(join(FIXTURES, 'expected.json'), 'utf8'))
const keys = JSON.parse(await readFile(join(FIXTURES, 'keys.json'), 'utf8'))
const MAIN = join(FIXTURES, 'main')

const temps: string[] = []
async function tempDir(): Promise<string> {
  const dir = await mkdtemp(join(tmpdir(), 'argo-vault-fixture-'))
  temps.push(dir)
  return dir
}
afterAll(async () => {
  for (const dir of temps) await rm(dir, { recursive: true, force: true })
})

// The reader must work with no network. Any attempt to reach one fails the test.
const realFetch = globalThis.fetch
beforeAll(() => {
  globalThis.fetch = (() => {
    throw new Error('network access attempted')
  }) as typeof fetch
})
afterAll(() => {
  globalThis.fetch = realFetch
})

async function cli(...argv: string[]): Promise<{ code: number; out: string; err: string }> {
  const out: string[] = []
  const err: string[] = []
  const code = await runCli(argv, { out: (l) => out.push(l), err: (l) => err.push(l), env: {} })
  return { code, out: out.join('\n'), err: err.join('\n') }
}

describe('fixture generation', () => {
  it('regenerates every file byte for byte under the seeded test random source', async () => {
    const { files } = await buildFixtures()
    const onDisk = await walk(FIXTURES)
    expect([...files.keys()].sort()).toEqual(onDisk)
    for (const [relative, bytes] of files) {
      const disk = new Uint8Array(await readFile(join(FIXTURES, relative)))
      expect(await sha256Hex(bytes), relative).toBe(await sha256Hex(disk))
    }
  })

  it('contains what the format plan asks for', () => {
    expect(expected.entriesNewestFirst.map((e: { entryType: string }) => e.entryType).sort()).toEqual(
      ['handwriting', 'photo', 'text', 'text', 'text', 'video', 'voice'],
    )
    expect(expected.conversations[0].batchSizes).toEqual([50, 5])
    const modes = new Set(expected.conversations[0].messagesInOrder.map((m: { inputMode: string }) => m.inputMode))
    expect([...modes].sort()).toEqual(['typed', 'voice'])
    expect(expected.conversations[0].sessions).toHaveLength(1)
    expect(expected.tombstones).toHaveLength(1)
    expect(expected.conflictSiblings).toHaveLength(1)
    expect(expected.vault.checkpointRevision).toBe(3)
    expect(expected.vault.listedSegmentRevisions).toEqual([4, 5])
    expect(expected.formatVersion2.formatVersion).toBe(2)
  })
})

describe('reading the fixture vault from a directory with only the recovery code', () => {
  let dek: CryptoKey
  let snapshot: VaultSnapshot
  const store = new DirectoryObjectStore(MAIN, { readOnly: true })

  beforeAll(async () => {
    dek = await unlockWithRecoveryCode(await readHeader(store), keys.recoveryCode)
    snapshot = await readVault(store, dek)
  })

  it('reads the expected head', () => {
    expect(snapshot.header.vaultId).toBe(expected.vault.vaultId)
    expect(snapshot.revision).toBe(expected.vault.revision)
    expect(snapshot.storageGeneration).toBe(expected.vault.storageGeneration)
    expect(snapshot.readOnly).toBe(false)
    expect(snapshot.pointer!.manifestSha256).toBe(expected.vault.manifestSha256)
    expect(snapshot.manifest!.counts).toEqual(expected.vault.counts)
    expect(snapshot.manifest!.checkpoint!.revision).toBe(expected.vault.checkpointRevision)
    expect(snapshot.manifest!.segments.map((s) => s.firstRevision)).toEqual(expected.vault.listedSegmentRevisions)
  })

  it('the header carries the legacy recovery slot unchanged', async () => {
    const vectors = join(PACKAGE_ROOT, '..', '..', 'web', 'src', 'lib', 'crypto', 'keys', '__fixtures__', 'recovery-vectors.json')
    const pinned = JSON.parse(await readFile(vectors, 'utf8')).cases[0]
    expect(snapshot.header.keySlots.recovery).toEqual(pinned.envelope)
    expect(keys.recoveryCode).toBe(pinned.code)
    expect(keys.dekHex).toBe(pinned.dekHex)
  })

  it('decrypts every entry to the expected plaintext, in timeline order', async () => {
    const entries = listEntries(snapshot.state)
    expect(entries.map((e) => e.id)).toEqual(expected.entriesNewestFirst.map((e: { id: string }) => e.id))
    for (const [i, entry] of entries.entries()) {
      const want = expected.entriesNewestFirst[i]
      const plain = await openEntry(dek, entry)
      expect(plain.fields).toEqual(want.fields)
      expect(plain.prompts).toEqual(want.prompts)
      expect(entry.rev).toBe(want.rev)
      expect(entry.entryType).toBe(want.entryType)
      expect(entry.updatedAtMs).toBe(want.updatedAtMs)
      expect(entry.links).toEqual(want.links)
      expect(mediaRefs(entry).map((m) => m.ref)).toEqual(want.attachmentRefs)
    }
  })

  it('decrypts the conversation, its two batches in order, and resolves a search chunk to one batch', async () => {
    const want = expected.conversations[0]
    const [conversation] = listConversations(snapshot.state)
    expect(conversation!.id).toBe(want.id)
    expect(conversation!.batchCount).toBe(want.batchCount)
    expect(await openFields(dek, conversation!.fields)).toEqual(want.fields)
    expect(conversation!.sessions.map((s) => ({ sessionId: s.sessionId, mode: s.mode, recordingRef: s.recording!.ref }))).toEqual(want.sessions)
    const messages = conversationMessages(snapshot.state, want.id)
    expect(messages).toHaveLength(want.messagesInOrder.length)
    for (const [i, message] of messages.entries()) {
      const plain = await openMessage(dek, message)
      expect(plain).toEqual(want.messagesInOrder[i])
    }
    const chunkMap = liveRecords(snapshot.state).find(isChunkMap)!
    expect(chunkMap.chunks).toEqual(want.chunkMap)
    expect(chunkMap.chunks.find((c) => c.chunkIndex === 2)!.batch).toBe(1)
  })

  it('decrypts the other record kinds', async () => {
    const records = liveRecords(snapshot.state).filter(isGeneric)
    expect(records.map((r) => r.id).sort()).toEqual(expected.otherRecords.map((r: { id: string }) => r.id).sort())
    for (const want of expected.otherRecords) {
      const record = records.find((r) => r.id === want.id)!
      expect(record.t).toBe(want.t)
      expect(await openGeneric(dek, record)).toEqual({ fields: want.fields, lists: want.lists })
    }
  })

  it('the memory carries the status and origin values the clients write', () => {
    // UserFactStatus.active and UserFactOrigin.extracted in the iOS app; the
    // web app and the migrator read and copy the same strings.
    const memory = liveRecords(snapshot.state).filter(isGeneric).find((r) => r.t === 'memory')!
    expect(memory.meta).toMatchObject({ status: 'active', origin: 'extracted', userAuthored: false })
  })

  it('keeps the deletion deleted, ignores the write over it, and honours the explicit undelete', () => {
    expect(tombstones(snapshot.state).map((t) => ({ id: t.id, itemType: t.itemType, rev: t.rev }))).toEqual(expected.tombstones)
    expect(snapshot.state.ignored).toEqual(expected.ignoredRecords)
    const live = new Set(liveRecords(snapshot.state).map((r) => r.id))
    expect(live.has('entry-deleted')).toBe(false)
    expect(live.has(expected.undeleted[0].id)).toBe(true)
  })

  it('decrypts every media object to the expected bytes', async () => {
    const refs = allMediaRefs(snapshot.state)
    expect(refs.map((m) => m.ref)).toEqual(expected.media.map((m: { ref: string }) => m.ref).sort())
    for (const want of expected.media) {
      const object = (await store.get(want.ref))!
      expect(await sha256Hex(object.bytes)).toBe(want.storedSha256)
      expect(refs.find((m) => m.ref === want.ref)!.sha256).toBe(want.recordedSha256)
      const plain = await decryptLLM1(dek, object.bytes)
      expect(plain).toHaveLength(want.plaintextBytes)
      expect(await sha256Hex(plain)).toBe(want.plaintextSha256)
    }
  })

  it('verifies: hash chain, checksums, counts and media', async () => {
    const report = await verifyVault(store, dek)
    expect(report.problems).toEqual([])
    expect(report).toMatchObject({ ok: true, revision: 5, chainVerified: 5, chainComplete: true, mediaChecked: 7, mediaWithoutHash: 4, ignoredRecords: 1 })
    expect(report.counts).toEqual(expected.vault.counts)
  })
})

describe('argo-vault-read', () => {
  it('verify passes on the fixture', async () => {
    const result = await cli('verify', MAIN, '--code', keys.recoveryCode)
    expect(result.err).toBe('')
    expect(result.code).toBe(0)
    expect(result.out).toContain('hash chain: 5 revision(s) verified, complete to revision 1')
    expect(result.out).toContain('entry=7')
    expect(result.out.trim().endsWith('OK')).toBe(true)
  })

  it('accepts the code from a file or the environment, and fails cleanly without or with a wrong one', async () => {
    const dir = await tempDir()
    const file = join(dir, 'code.txt')
    await writeFile(file, `${keys.recoveryCode.toLowerCase()}\n`)
    expect((await cli('verify', MAIN, '--code-file', file)).code).toBe(0)
    const out: string[] = []
    expect(await runCli(['verify', MAIN], { out: (l) => out.push(l), err: () => {}, env: { ARGO_VAULT_RECOVERY_CODE: keys.recoveryCode } })).toBe(0)
    const none = await cli('verify', MAIN)
    expect(none.code).toBe(1)
    expect(none.err).toContain('No recovery code')
    const wrong = await cli('verify', MAIN, '--code', 'AAAA-BBBB-CCCC')
    expect(wrong.code).toBe(1)
    expect(wrong.err).toContain('KeyError')
    expect((await cli('nonsense', MAIN)).code).toBe(2)
    expect((await cli('export', MAIN, '--code', keys.recoveryCode)).code).toBe(2)
  })

  it('list prints every live item and the deletion, newest entry first', async () => {
    const result = await cli('list', MAIN, '--code', keys.recoveryCode)
    expect(result.code).toBe(0)
    const lines = result.out.split('\n').map((l) => l.split('\t'))
    expect(lines.filter((l) => l[0] === 'entry').map((l) => l[1])).toEqual(expected.entriesNewestFirst.map((e: { id: string }) => e.id))
    expect(lines.find((l) => l[1] === 'entry-text')![4]).toBe('Morning pages (edited)')
    expect(lines.filter((l) => l[0] === 'conversation')).toHaveLength(1)
    expect(lines.filter((l) => l[0] === 'tombstone').map((l) => l[1])).toEqual(['entry-deleted'])
    expect(result.out).not.toContain('must stay deleted')
  })

  it('export writes plaintext markdown and decrypted media', async () => {
    const out = await tempDir()
    const result = await cli('export', MAIN, out, '--code', keys.recoveryCode)
    expect(result.err).toBe('')
    expect(result.code).toBe(0)
    const files = await walk(out)
    expect(files.filter((f) => f.startsWith('entries/'))).toHaveLength(expected.entriesNewestFirst.length)
    for (const want of expected.entriesNewestFirst) {
      const file = files.find((f) => f.startsWith('entries/') && f.endsWith(`_${want.id}.md`))!
      const markdown = await readFile(join(out, file), 'utf8')
      expect(markdown.startsWith(`# ${want.fields.title}\n`)).toBe(true)
      for (const value of [...Object.values(want.fields), ...want.prompts]) expect(markdown).toContain(value as string)
    }
    const conversation = await readFile(join(out, files.find((f) => f.startsWith('conversations/'))!), 'utf8')
    let cursor = 0
    for (const message of expected.conversations[0].messagesInOrder) {
      const at = conversation.indexOf(message.text, cursor)
      expect(at, message.id).toBeGreaterThanOrEqual(cursor)
      cursor = at + message.text.length
    }
    for (const want of expected.media) {
      const plain = new Uint8Array(await readFile(join(out, 'media', want.ref)))
      expect(await sha256Hex(plain), want.ref).toBe(want.plaintextSha256)
    }
    for (const want of expected.otherRecords) {
      const file = files.find((f) => f.startsWith(`records/${want.t}/`) && JSON.stringify(want.id).length > 0 && f.includes(want.id.replace(/[^A-Za-z0-9._-]/g, '_')))!
      expect(JSON.parse(await readFile(join(out, file), 'utf8')).fields).toEqual(want.fields)
    }
    const everything = (await Promise.all(files.filter((f) => !f.startsWith('media/')).map((f) => readFile(join(out, f), 'utf8')))).join('\n')
    expect(everything).not.toContain('must stay deleted')
    expect(everything).not.toContain('Readers must ignore it')
    expect(JSON.parse(await readFile(join(out, 'index.json'), 'utf8')).deleted.map((d: { id: string }) => d.id)).toEqual(['entry-deleted'])
  })

  it('exportVault reports a media object that fails its hash instead of writing it', async () => {
    const copy = await tempDir()
    await cp(MAIN, copy, { recursive: true })
    const store = new DirectoryObjectStore(copy)
    const dek = await unlockWithRecoveryCode(await readHeader(store), keys.recoveryCode)
    const snapshot = await readVault(store, dek)
    const hashed = expected.media.find((m: { recordedSha256: string | null }) => m.recordedSha256 !== null)
    const bytes = new Uint8Array(await readFile(join(copy, hashed.ref)))
    await writeFile(join(copy, hashed.ref), bytes.subarray(0, bytes.length - 3))
    const out = await tempDir()
    const result = await exportVault(store, dek, snapshot, out)
    expect(result.problems).toHaveLength(1)
    expect(result.files).not.toContain(`media/${hashed.ref}`)
  })

  it('verify fails on a copy with a tampered pointer, manifest or segment, and on a rollback', async () => {
    const head = JSON.parse(await readFile(join(MAIN, 'vault', 'current'), 'utf8'))
    const segments = (await walk(join(MAIN, 'vault', 'segments'))).map((k) => `vault/segments/${k}`)
    const targets = ['vault/current', head.manifestKey, 'vault/manifests/000000000001-op-0001-migration', ...segments]
    for (const target of targets) {
      const copy = await tempDir()
      await cp(MAIN, copy, { recursive: true })
      const bytes = new Uint8Array(await readFile(join(copy, target)))
      const i = Math.floor(bytes.length / 2)
      bytes[i] = bytes[i]! ^ 0x01
      await writeFile(join(copy, target), bytes)
      const result = await cli('verify', copy, '--code', keys.recoveryCode)
      expect(result.code, target).toBe(1)
      expect(result.out, target).toContain('FAILED')
    }
    const rollback = await cli('verify', MAIN, '--code', keys.recoveryCode, '--last-seen', '6')
    expect(rollback.code).toBe(1)
    expect(rollback.err).toContain('RollbackError')
  })

  it('reads the formatVersion 2 fixture read-only', async () => {
    const result = await cli('verify', join(FIXTURES, 'format-v2'), '--code', keys.recoveryCode)
    expect(result.code).toBe(0)
    expect(result.out).toContain('format version 2 (newer than this reader: read-only)')
  })

  it('never writes into the vault directory', async () => {
    const before = await walk(MAIN)
    await cli('verify', MAIN, '--code', keys.recoveryCode)
    await cli('list', MAIN, '--code', keys.recoveryCode)
    expect(await walk(MAIN)).toEqual(before)
    await expect(new DirectoryObjectStore(MAIN, { readOnly: true }).put('x', new Uint8Array(1))).rejects.toThrow('read-only')
  })

  // Needs the compiled build, or a Node that runs TypeScript sources directly.
  const canRunBin = existsSync(join(PACKAGE_ROOT, 'dist', 'node', 'cli.js')) || Boolean((process.features as { typescript?: unknown }).typescript)
  it.skipIf(!canRunBin)('the bin script runs as a separate process', async () => {
    const out = await tempDir()
    const env = { PATH: process.env.PATH ?? '', ARGO_VAULT_RECOVERY_CODE: keys.recoveryCode }
    const bin = join(PACKAGE_ROOT, 'bin', 'argo-vault-read')
    const verify = await run(process.execPath, [bin, 'verify', MAIN], { env })
    expect(verify.stdout.trim().endsWith('OK')).toBe(true)
    const exported = await run(process.execPath, [bin, 'export', MAIN, out], { env })
    expect(exported.stdout).toContain('exported 7 entries, 1 conversations (55 messages), 7 media objects')
    await expect(run(process.execPath, [bin, 'verify', MAIN], { env: { PATH: env.PATH, ARGO_VAULT_RECOVERY_CODE: 'AAAA' } })).rejects.toMatchObject({ code: 1 })
  })
})

describe('the codec and reader use no network API', () => {
  it('no source file imports a network module or calls fetch', async () => {
    const sources = (await walk(join(PACKAGE_ROOT, 'src'))).filter((f) => f.endsWith('.ts'))
    expect(sources.length).toBeGreaterThan(10)
    for (const file of sources) {
      const text = await readFile(join(PACKAGE_ROOT, 'src', file), 'utf8')
      expect(text, file).not.toMatch(/node:(http|https|http2|net|tls|dgram|dns)|\bfetch\(|XMLHttpRequest|WebSocket/)
    }
    const shared = sources.filter((f) => !f.startsWith('node/'))
    for (const file of shared) {
      const text = await readFile(join(PACKAGE_ROOT, 'src', file), 'utf8')
      expect(text, file).not.toMatch(/from 'node:|\bBuffer\.|process\./)
    }
  })

  it('the package declares no runtime dependencies', async () => {
    const pkg = JSON.parse(await readFile(join(PACKAGE_ROOT, 'package.json'), 'utf8'))
    expect(pkg.dependencies ?? {}).toEqual({})
  })
})
