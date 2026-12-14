// An ObjectStore over a local directory: a downloaded copy of a vault, or a
// vault kept on disk. Keys map to relative paths under the root.
//
// If-None-Match: * is atomic (exclusive create). If-Match compares and then
// renames a temporary file into place, which is safe within one process but is
// not a lock against another process writing the same directory.

import { mkdir, readdir, readFile, rename, writeFile } from 'node:fs/promises'
import { dirname, join, resolve, sep } from 'node:path'
import { FormatError, PreconditionFailedError, VaultError } from '../errors.ts'
import { contentEtag, type ObjectStore, type PutCondition, type StoredObject } from '../store.ts'

function isNodeError(err: unknown, code: string): boolean {
  return !!err && typeof err === 'object' && (err as { code?: unknown }).code === code
}

export class DirectoryObjectStore implements ObjectStore {
  readonly root: string
  readonly readOnly: boolean
  private counter = 0

  constructor(root: string, options: { readOnly?: boolean } = {}) {
    this.root = resolve(root)
    this.readOnly = options.readOnly ?? false
  }

  private pathFor(key: string): string {
    if (key.length === 0 || key.startsWith('/') || key.includes('\\') || key.includes('\u0000')) {
      throw new FormatError(`Invalid object key ${JSON.stringify(key)}`)
    }
    for (const part of key.split('/')) {
      if (part === '' || part === '.' || part === '..') throw new FormatError(`Invalid object key ${JSON.stringify(key)}`)
    }
    const full = resolve(this.root, ...key.split('/'))
    if (!full.startsWith(this.root + sep)) throw new FormatError(`Object key ${JSON.stringify(key)} leaves the root`)
    return full
  }

  async get(key: string): Promise<StoredObject | null> {
    try {
      const bytes = new Uint8Array(await readFile(this.pathFor(key)))
      return { bytes, etag: await contentEtag(bytes) }
    } catch (err) {
      if (isNodeError(err, 'ENOENT') || isNodeError(err, 'EISDIR') || isNodeError(err, 'ENOTDIR')) return null
      throw err
    }
  }

  async put(key: string, bytes: Uint8Array, condition: PutCondition = {}): Promise<{ etag: string }> {
    if (this.readOnly) throw new VaultError('This directory store is read-only')
    const path = this.pathFor(key)
    await mkdir(dirname(path), { recursive: true })
    const etag = await contentEtag(bytes)
    if (condition.ifNoneMatch === '*') {
      try {
        await writeFile(path, bytes, { flag: 'wx' })
      } catch (err) {
        if (isNodeError(err, 'EEXIST')) throw new PreconditionFailedError(key)
        throw err
      }
      return { etag }
    }
    if (condition.ifMatch !== undefined) {
      const current = await this.get(key)
      if (!current || current.etag !== condition.ifMatch) throw new PreconditionFailedError(key)
    }
    const temp = `${path}.tmp-${process.pid}-${this.counter++}`
    await writeFile(temp, bytes, { flag: 'wx' })
    await rename(temp, path)
    return { etag }
  }

  async list(prefix: string): Promise<string[]> {
    const slash = prefix.lastIndexOf('/')
    const dirKey = slash >= 0 ? prefix.slice(0, slash) : ''
    const start = dirKey === '' ? this.root : this.pathFor(dirKey)
    const out: string[] = []
    const walk = async (dir: string, keyPrefix: string): Promise<void> => {
      let entries
      try {
        entries = await readdir(dir, { withFileTypes: true })
      } catch (err) {
        if (isNodeError(err, 'ENOENT') || isNodeError(err, 'ENOTDIR')) return
        throw err
      }
      for (const entry of entries) {
        const key = keyPrefix === '' ? entry.name : `${keyPrefix}/${entry.name}`
        if (entry.isDirectory()) await walk(join(dir, entry.name), key)
        else if (entry.isFile() && key.startsWith(prefix)) out.push(key)
      }
    }
    await walk(start, dirKey)
    return out.sort()
  }
}
