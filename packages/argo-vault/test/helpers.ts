import { readdir, readFile } from 'node:fs/promises'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { fromHex, importDek, MemoryObjectStore, seal, type RecordDraft, type RandomSource } from '../src/index.ts'
import { TEST_DEK_HEX } from '../src/testing.ts'

export const PACKAGE_ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..')
export const FIXTURES = join(PACKAGE_ROOT, 'fixtures', 'v1')

export function testDek(): Promise<CryptoKey> {
  return importDek(fromHex(TEST_DEK_HEX))
}

/** Every file under `dir`, as relative POSIX paths, sorted. */
export async function walk(dir: string, prefix = ''): Promise<string[]> {
  const out: string[] = []
  for (const entry of await readdir(dir, { withFileTypes: true })) {
    const key = prefix === '' ? entry.name : `${prefix}/${entry.name}`
    if (entry.isDirectory()) out.push(...(await walk(join(dir, entry.name), key)))
    else out.push(key)
  }
  return out.sort()
}

/** Load a fixture vault into memory so a test can tamper with it freely. */
export async function loadFixture(name: 'main' | 'format-v2'): Promise<MemoryObjectStore> {
  const store = new MemoryObjectStore()
  const root = join(FIXTURES, name)
  for (const key of await walk(root)) await store.put(key, new Uint8Array(await readFile(join(root, key))))
  store.writes = 0
  return store
}

export async function entryDraft(
  dek: CryptoKey,
  id: string,
  title: string,
  content: string,
  rng?: RandomSource,
  extra: Record<string, unknown> = {},
): Promise<RecordDraft> {
  return {
    t: 'entry',
    id,
    createdAtMs: 1_700_000_000_000,
    updatedAtMs: 1_700_000_000_000,
    entryType: 'text',
    wordCount: content.split(/\s+/).length,
    excludeFromShare: false,
    fields: {
      title: await seal(dek, title, 'journals.title', rng),
      content: await seal(dek, content, 'journals.content', rng),
    },
    prompts: [],
    meta: {},
    attachments: [],
    graph: null,
    links: [],
    ...extra,
  } as RecordDraft
}

export function tombstoneDraft(id: string): RecordDraft {
  return { t: 'tombstone', id, itemType: 'entry', deletedAtMs: 1_700_000_100_000, releasedRefs: [] }
}

/** Replace one character of a stored JSON object's text, keeping it valid UTF-8. */
export async function mutateText(store: MemoryObjectStore, key: string, edit: (text: string) => string): Promise<void> {
  const found = await store.get(key)
  if (!found) throw new Error(`no object ${key}`)
  await store.put(key, new TextEncoder().encode(edit(new TextDecoder().decode(found.bytes))))
}

/** Flip one bit in the middle of a stored object. */
export async function flipByte(store: MemoryObjectStore, key: string): Promise<void> {
  const found = await store.get(key)
  if (!found) throw new Error(`no object ${key}`)
  const bytes = found.bytes.slice()
  const i = Math.floor(bytes.length / 2)
  bytes[i] = bytes[i]! ^ 0x01
  await store.put(key, bytes)
}
