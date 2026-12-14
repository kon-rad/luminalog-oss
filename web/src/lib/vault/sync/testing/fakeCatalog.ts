// TEST SUPPORT ONLY. An in-memory catalog that applies the rules of the real
// commit, changes, timeline and items routes: one revision at a time on top of
// the head, answers stored by operation ID, generation, pause and client format
// checks, timeline order `createdAtMs DESC, itemId DESC` in UTF-8 byte order,
// 20 refs a page, at most 100 IDs and 500 delta rows.

import {
  CLIENT_FORMAT_VERSION,
  CatalogError,
  CatalogNetworkError,
  ClientUpdateRequiredError,
  PredecessorMismatchError,
  StaleGenerationError,
  VaultUnavailableError,
  WritesPausedError,
  type AccountResponse,
  type CatalogApi,
  type ChangeItem,
  type ChangesResponse,
  type CommitRequest,
  type CommitResponse,
  type ItemRef,
  type TimelineResponse,
  type TimelineType,
  type VaultAccount,
} from '../catalogClient'

const encoder = new TextEncoder()

/** Byte order of the UTF-8 encoding, as the catalog sorts item IDs. */
export function compareItemIds(a: string, b: string): number {
  const x = encoder.encode(a)
  const y = encoder.encode(b)
  for (let i = 0; i < Math.min(x.length, y.length); i++) {
    if (x[i] !== y[i]) return x[i]! - y[i]!
  }
  return x.length - y.length
}

interface UserState {
  account: VaultAccount
  operations: Map<string, CommitResponse>
  items: Map<string, ChangeItem>
  commits: CommitRequest[]
}

export type CatalogFault =
  /** The request never arrives. */
  | 'before'
  /** The request is applied and the response is lost. */
  | 'after'

export class FakeCatalog {
  private readonly users = new Map<string, UserState>()
  /** Every call, for assertions on what was sent. */
  readonly calls: { uid: string; route: string; deviceId?: string }[] = []
  /** When set, the next commit fails this way, once. */
  commitFault: CatalogFault | null = null
  /** When true, every route fails as if the API were unreachable. */
  offline = false
  /** When true, every route answers 503. */
  unavailable = false

  addVaultAccount(uid: string, vaultId: string, storageGeneration = 1): VaultAccount {
    const account: VaultAccount = {
      backend: 'vault',
      migrationState: 'switched',
      storageGeneration,
      storageKind: 'argo_s3',
      vaultId,
      headRevision: 0,
      headManifestSha256: null,
      writesPaused: false,
      minFormatVersion: 1,
      root: `users/${uid}/`,
    }
    this.users.set(uid, { account, operations: new Map(), items: new Map(), commits: [] })
    return account
  }

  user(uid: string): UserState {
    const found = this.users.get(uid)
    if (!found) throw new Error(`no catalog account for ${uid}`)
    return found
  }

  /** Change account facts, for example `{ writesPaused: true }`. */
  patchAccount(uid: string, patch: Partial<VaultAccount>): void {
    const u = this.user(uid)
    u.account = { ...u.account, ...patch }
  }

  /** The catalog as one signed-in user sees it. */
  api(uid: string, deviceId = 'device-test', formatVersion = CLIENT_FORMAT_VERSION): CatalogApi {
    const guard = (route: string) => {
      this.calls.push({ uid, route, deviceId })
      if (this.offline) throw new CatalogNetworkError()
      if (this.unavailable) throw new VaultUnavailableError()
    }
    return {
      getAccount: async (): Promise<AccountResponse> => {
        guard('account')
        const u = this.users.get(uid)
        return u ? { ...u.account } : { backend: 'firestore', migrationState: 'none' }
      },
      commitRevision: async (request: CommitRequest): Promise<CommitResponse> => {
        guard('revisions')
        if (this.commitFault === 'before') {
          this.commitFault = null
          throw new CatalogNetworkError()
        }
        const response = this.commit(uid, request, formatVersion)
        if (this.commitFault === 'after') {
          this.commitFault = null
          throw new CatalogNetworkError()
        }
        return response
      },
      changes: async (after: number, limit = 200): Promise<ChangesResponse> => {
        guard('changes')
        const u = this.user(uid)
        const ordered = [...u.items.values()]
          .filter((i) => i.revision > after)
          .sort((a, b) => a.revision - b.revision || compareItemIds(a.itemId, b.itemId))
        // Pages never split one revision.
        const page: ChangeItem[] = []
        for (const item of ordered) {
          if (page.length >= limit && page[page.length - 1]!.revision !== item.revision) break
          page.push(item)
        }
        const hasMore = page.length < ordered.length
        return {
          items: structuredClone(page),
          cursor: hasMore ? page[page.length - 1]!.revision : u.account.headRevision,
          headRevision: u.account.headRevision,
          hasMore,
        }
      },
      timeline: async (type: TimelineType, before: string | null = null, limit = 20): Promise<TimelineResponse> => {
        guard('timeline')
        const u = this.user(uid)
        const size = Math.min(limit, 20)
        let cursor: { createdAtMs: number; itemId: string } | null = null
        if (before) {
          const dot = before.indexOf('.')
          cursor = { createdAtMs: Number(before.slice(0, dot)), itemId: before.slice(dot + 1) }
        }
        const ordered = [...u.items.values()]
          .filter((i) => i.itemType === type && !i.deleted)
          .filter(
            (i) =>
              !cursor ||
              i.createdAtMs < cursor.createdAtMs ||
              (i.createdAtMs === cursor.createdAtMs && compareItemIds(i.itemId, cursor.itemId) < 0),
          )
          .sort((a, b) => b.createdAtMs - a.createdAtMs || compareItemIds(b.itemId, a.itemId))
        const refs = ordered.slice(0, size)
        const last = refs[refs.length - 1]
        return {
          refs: refs.map(toRef),
          next: ordered.length > size && last ? `${last.createdAtMs}.${last.itemId}` : null,
          headRevision: u.account.headRevision,
        }
      },
      items: async (ids: string[]): Promise<ItemRef[]> => {
        guard('items')
        if (ids.length > 100) throw new CatalogError(400, 'invalid_request')
        const u = this.user(uid)
        const out: ItemRef[] = []
        for (const id of new Set(ids)) {
          const item = u.items.get(id)
          if (item && !item.deleted) out.push(toRef(item))
        }
        return out
      },
    }
  }

  private commit(uid: string, request: CommitRequest, formatVersion: number): CommitResponse {
    const u = this.user(uid)
    if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(request.operationId)) {
      throw new CatalogError(400, 'invalid_request', 'operationId must be a UUID')
    }
    if (request.delta.length > 500) throw new CatalogError(400, 'invalid_request')
    const prior = u.operations.get(request.operationId.toLowerCase())
    if (prior) return { ...prior, replayed: true }
    if (request.storageGeneration !== u.account.storageGeneration) {
      throw new StaleGenerationError(u.account.storageGeneration)
    }
    if (u.account.writesPaused) throw new WritesPausedError()
    if (formatVersion < u.account.minFormatVersion) throw new ClientUpdateRequiredError(u.account.minFormatVersion)
    if (
      request.expectedPredecessor !== u.account.headRevision ||
      request.revision !== u.account.headRevision + 1
    ) {
      throw new PredecessorMismatchError(u.account.headRevision)
    }
    const seen = new Set<string>()
    for (const row of request.delta) {
      if (seen.has(row.itemId)) throw new CatalogError(400, 'invalid_request', `delta repeats item ${row.itemId}`)
      seen.add(row.itemId)
      const existing = u.items.get(row.itemId)
      if (!existing || existing.revision < request.revision) {
        u.items.set(row.itemId, {
          itemId: row.itemId,
          itemType: row.itemType,
          parentId: row.parentId ?? null,
          entryType: row.entryType ?? null,
          revision: request.revision,
          deleted: row.deleted,
          createdAtMs: row.createdAtMs,
          updatedAtMs: row.updatedAtMs,
          segmentKey: row.segmentKey,
          refs: [...(row.refs ?? [])],
          flags: { ...(row.flags ?? {}) },
        })
      }
    }
    const response: CommitResponse = { committed: true, revision: request.revision, cursor: request.revision, replayed: false }
    u.operations.set(request.operationId.toLowerCase(), response)
    u.commits.push(structuredClone(request))
    u.account = { ...u.account, headRevision: request.revision, headManifestSha256: request.manifestSha256 }
    return { ...response }
  }
}

function toRef(item: ChangeItem): ItemRef {
  const thumbnail = item.flags.thumbnailRef
  return {
    itemId: item.itemId,
    itemType: item.itemType,
    parentId: item.parentId,
    entryType: item.entryType,
    createdAtMs: item.createdAtMs,
    updatedAtMs: item.updatedAtMs,
    revision: item.revision,
    segmentKey: item.segmentKey,
    refs: [...item.refs],
    thumbnailRef: typeof thumbnail === 'string' && thumbnail.length > 0 ? thumbnail : null,
  }
}
