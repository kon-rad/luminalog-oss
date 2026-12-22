// A small in-memory stand-in for the parts of Firestore the credits code uses:
// documents addressed by collection and id, merge writes, transactions, and
// range queries on the document id or a field. Test-only.

type Data = Record<string, any>

function isPlainObject(x: any): x is Data {
  return x !== null && typeof x === 'object' && !Array.isArray(x) && Object.getPrototypeOf(x) === Object.prototype
}
function deepMerge(target: Data, patch: Data): Data {
  const out = { ...target }
  for (const [k, v] of Object.entries(patch)) {
    out[k] = isPlainObject(v) && isPlainObject(out[k]) ? deepMerge(out[k], v) : v
  }
  return out
}

export class MemoryFirestore {
  /** `collection/id` to document data. */
  docs = new Map<string, Data>()
  /** Number of document writes, to prove a path wrote nothing. */
  writes = 0
  /** Set to make the next matching operation throw: `(op, path) => boolean`. */
  failWhen: ((op: 'get' | 'set' | 'transaction' | 'query', path: string) => boolean) | null = null

  private check(op: 'get' | 'set' | 'transaction' | 'query', path: string): void {
    if (this.failWhen?.(op, path)) throw new Error(`firestore ${op} failed: ${path}`)
  }

  data(path: string): Data | undefined {
    return this.docs.get(path)
  }

  /** Paths in a collection, sorted by id. */
  ids(collection: string): string[] {
    return [...this.docs.keys()].filter(k => k.startsWith(`${collection}/`)).map(k => k.slice(collection.length + 1)).sort()
  }

  private write(path: string, data: Data, opts?: { merge?: boolean }): void {
    this.check('set', path)
    this.writes++
    this.docs.set(path, opts?.merge ? deepMerge(this.docs.get(path) ?? {}, data) : { ...data })
  }

  private snapshot(path: string, id: string) {
    this.check('get', path)
    const d = this.docs.get(path)
    return { exists: d !== undefined, id, data: () => (d === undefined ? undefined : structuredCloneSafe(d)) }
  }

  collection(name: string) {
    const self = this
    const query = (filters: Array<{ field: unknown; op: string; value: any }>, max?: number) => ({
      where(field: unknown, op: string, value: any) { return query([...filters, { field, op, value }], max) },
      orderBy(_field: unknown) { return query(filters, max) },
      limit(n: number) { return query(filters, n) },
      async get() {
        self.check('query', name)
        const docs = self.ids(name)
          .map(id => ({ id, data: self.docs.get(`${name}/${id}`)! }))
          .filter(({ id, data }) => filters.every(({ field, op, value }) => {
            const actual = typeof field === 'string' ? data[field] : id
            if (op === '==') return actual === value
            if (op === '>=') return actual >= value
            if (op === '<') return actual < value
            throw new Error(`unsupported operator ${op}`)
          }))
          .slice(0, max ?? Infinity)
          .map(({ id, data }) => ({ id, data: () => structuredCloneSafe(data) }))
        return { docs, empty: docs.length === 0 }
      },
    })
    return {
      doc(id: string) {
        const path = `${name}/${id}`
        return {
          id, path,
          async get() { return self.snapshot(path, id) },
          async set(data: Data, opts?: { merge?: boolean }) { self.write(path, data, opts) },
        }
      },
      ...query([]),
    }
  }

  async runTransaction<T>(fn: (tx: any) => Promise<T>): Promise<T> {
    this.check('transaction', '')
    const pending: Array<() => void> = []
    let wrote = false
    const tx = {
      get: async (ref: { path: string; id: string }) => {
        if (wrote) throw new Error('Firestore transactions require all reads before any write')
        return this.snapshot(ref.path, ref.id)
      },
      set: (ref: { path: string }, data: Data, opts?: { merge?: boolean }) => {
        wrote = true
        pending.push(() => this.write(ref.path, data, opts))
      },
    }
    const result = await fn(tx)
    for (const apply of pending) apply()
    return result
  }
}

function structuredCloneSafe(d: Data): Data {
  // Field-value sentinels (server timestamps) are class instances; keep them by reference.
  const out: Data = {}
  for (const [k, v] of Object.entries(d)) out[k] = isPlainObject(v) ? structuredCloneSafe(v) : v
  return out
}

export function asFirestore(memory: MemoryFirestore): FirebaseFirestore.Firestore {
  return memory as unknown as FirebaseFirestore.Firestore
}
