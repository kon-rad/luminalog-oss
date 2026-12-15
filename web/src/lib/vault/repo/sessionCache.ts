// A least-recently-used cache with a cap on entries and on total weight. It
// lives in memory only: nothing it holds is written to disk, and `clear` drops
// everything when the session ends or the account changes.

export class BoundedCache<K, V> {
  private readonly entries = new Map<K, { value: V; weight: number }>()
  private total = 0

  constructor(
    private readonly maxEntries: number,
    private readonly maxWeight: number = Number.POSITIVE_INFINITY,
    private readonly weigh: (value: V) => number = () => 1,
  ) {}

  get size(): number {
    return this.entries.size
  }

  get weight(): number {
    return this.total
  }

  has(key: K): boolean {
    return this.entries.has(key)
  }

  get(key: K): V | undefined {
    const found = this.entries.get(key)
    if (!found) return undefined
    // Move to the newest position.
    this.entries.delete(key)
    this.entries.set(key, found)
    return found.value
  }

  set(key: K, value: V): void {
    this.delete(key)
    const weight = Math.max(0, this.weigh(value))
    // A value larger than the whole budget is not kept at all.
    if (weight > this.maxWeight) return
    this.entries.set(key, { value, weight })
    this.total += weight
    while (this.entries.size > this.maxEntries || this.total > this.maxWeight) {
      const oldest = this.entries.keys().next()
      if (oldest.done) break
      this.delete(oldest.value)
    }
  }

  delete(key: K): void {
    const found = this.entries.get(key)
    if (!found) return
    this.entries.delete(key)
    this.total -= found.weight
  }

  clear(): void {
    this.entries.clear()
    this.total = 0
  }
}

/** Rough size of a JSON-like value in characters, for cache budgets. */
export function roughSize(value: unknown): number {
  if (value === null || value === undefined) return 4
  if (typeof value === 'string') return value.length + 2
  if (typeof value === 'number' || typeof value === 'boolean') return 8
  if (value instanceof Date) return 24
  if (value instanceof Uint8Array) return value.length
  if (Array.isArray(value)) return value.reduce((sum: number, item) => sum + roughSize(item), 2)
  if (typeof value === 'object') {
    let sum = 2
    for (const [k, v] of Object.entries(value as Record<string, unknown>)) sum += k.length + 3 + roughSize(v)
    return sum
  }
  return 8
}
