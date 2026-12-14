// TEST SUPPORT ONLY. An object store that can interrupt a write before it
// reaches storage, or apply it and lose the response.

import type { ObjectStore, PutCondition, StoredObject } from '@argo/vault'

export type StoreFault = 'before' | 'after'

export class FaultStore implements ObjectStore {
  /** Fault for the next put whose key matches `match`, once. */
  fault: { match: (key: string) => boolean; when: StoreFault } | null = null
  /** When true, every request fails as a network error. */
  offline = false
  readonly puts: string[] = []
  gets = 0

  constructor(readonly inner: ObjectStore) {}

  async get(key: string): Promise<StoredObject | null> {
    if (this.offline) throw new TypeError('fetch failed')
    this.gets++
    return this.inner.get(key)
  }

  async put(key: string, bytes: Uint8Array, condition?: PutCondition): Promise<{ etag: string }> {
    if (this.offline) throw new TypeError('fetch failed')
    const fault = this.fault && this.fault.match(key) ? this.fault : null
    if (fault) this.fault = null
    if (fault?.when === 'before') throw new TypeError('fetch failed')
    const result = await this.inner.put(key, bytes, condition)
    this.puts.push(key)
    if (fault?.when === 'after') throw new TypeError('fetch failed')
    return result
  }

  list(prefix: string): Promise<string[]> {
    return this.inner.list(prefix)
  }
}
