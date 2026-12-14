// The vault counterpart of a Firestore snapshot listener: run a query now, run
// it again whenever something it could show changed (a local edit, a finished
// sync pass, a change pulled from another device), and deliver results in
// order.

import type { TimelineType } from '../sync/catalogClient'
import type { ViewRecord } from './reader'
import type { VaultSession } from './session'

/**
 * Run `load` and call `onData` with its result, then again after every change.
 * A result that finishes after a newer one has been delivered is dropped, so
 * an older read never replaces a newer one. Returns the unsubscribe function.
 */
export function liveQuery<T>(
  session: VaultSession,
  load: () => Promise<T>,
  onData: (value: T) => void,
  onError?: (e: unknown) => void,
  relevant: (itemIds: string[]) => boolean = () => true,
): () => void {
  let latest = 0
  let stopped = false
  const run = () => {
    const seq = ++latest
    load()
      .then((value) => {
        if (stopped || seq !== latest) return
        onData(value)
      })
      .catch((err) => {
        if (stopped || seq !== latest) return
        console.warn('[vault] live query failed:', String(err))
        onError?.(err)
      })
  }
  const unsubscribe = session.reader.subscribe((ids) => {
    if (relevant(ids)) run()
  })
  const release = session.watch()
  run()
  return () => {
    stopped = true
    unsubscribe()
    release()
  }
}

/** A timeline that grows by pages of 20 and reloads the pages it already shows. */
export class TimelineFeed {
  pages = 1
  hasMore = false
  private reload: (() => void) | null = null

  constructor(
    private readonly session: VaultSession,
    private readonly type: TimelineType,
  ) {}

  /** The first `pages` pages, newest first. */
  async load(): Promise<ViewRecord[]> {
    const out: ViewRecord[] = []
    const seen = new Set<string>()
    let before: string | null = null
    for (let page = 0; page < this.pages; page++) {
      const result = await this.session.reader.timeline(this.type, before)
      for (const record of result.records) {
        if (seen.has(record.id)) continue
        seen.add(record.id)
        out.push(record)
      }
      before = result.next
      if (!before) break
    }
    this.hasMore = before !== null
    return out
  }

  onReload(reload: () => void): void {
    this.reload = reload
  }

  /** Show one more page. Resolves to whether yet another page exists. */
  more(): void {
    if (!this.hasMore) return
    this.pages++
    this.reload?.()
  }
}

const feeds = new WeakMap<VaultSession, Map<TimelineType, Set<TimelineFeed>>>()

export function registerFeed(session: VaultSession, type: TimelineType, feed: TimelineFeed): () => void {
  let byType = feeds.get(session)
  if (!byType) feeds.set(session, (byType = new Map()))
  let set = byType.get(type)
  if (!set) byType.set(type, (set = new Set()))
  set.add(feed)
  return () => set.delete(feed)
}

/** Ask every open timeline of this type for one more page. True when any of them had more to show. */
export function loadMore(session: VaultSession, type: TimelineType): boolean {
  let any = false
  for (const feed of feeds.get(session)?.get(type) ?? []) {
    if (feed.hasMore) {
      any = true
      feed.more()
    }
  }
  return any
}

/** A live timeline: page one now, more pages on `loadMore`, reloaded on every change. */
export function liveTimeline<T>(
  session: VaultSession,
  type: TimelineType,
  decode: (records: ViewRecord[]) => Promise<T>,
  onData: (value: T) => void,
  onError?: (e: unknown) => void,
): () => void {
  const feed = new TimelineFeed(session, type)
  const unregister = registerFeed(session, type, feed)
  // A change event and a "more" request rerun through the same guard: only the latest load is delivered.
  const load = async () => decode(await feed.load())
  let latest = 0
  let stopped = false
  const run = () => {
    const seq = ++latest
    load()
      .then((value) => {
        if (stopped || seq !== latest) return
        onData(value)
      })
      .catch((err) => {
        if (stopped || seq !== latest) return
        console.warn(`[vault] ${type} timeline failed:`, String(err))
        onError?.(err)
      })
  }
  feed.onReload(run)
  const unsubscribe = session.reader.subscribe(() => run())
  const release = session.watch()
  run()
  return () => {
    stopped = true
    unsubscribe()
    release()
    unregister()
  }
}
