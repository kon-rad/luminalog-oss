import Foundation

/// An in-memory catalog that applies the rules of the API routes: one head per
/// account, a commit accepted only on the expected predecessor, the first
/// answer stored by operation ID and returned again on a retry, and the
/// refusals for a stale generation, paused writes and a client that is too old.
/// Several clients may share one instance to act as devices of one account.
final class MockCatalogClient: CatalogClient, @unchecked Sendable {

    /// When a commit should fail: before the catalog applies it, or after (a lost response).
    enum CommitFault {
        case beforeApply
        case afterApply
    }

    private struct Row {
        var delta: VaultDeltaRow
        var revision: Int
    }

    private let lock = NSLock()
    private var account: VaultAccount
    private var rows: [String: Row] = [:]
    private var answers: [String: VaultCommitResponse] = [:]
    private var commitFaults: [CommitFault] = []
    private(set) var commitCalls = 0
    private(set) var timelineCalls = 0
    private(set) var itemCalls = 0
    private(set) var accountCalls = 0
    /// Every commit the catalog accepted for the first time, in order.
    private(set) var accepted: [VaultCommitRequest] = []

    init(vaultId: String, storageGeneration: Int = 1) {
        account = VaultAccount(
            backend: "vault", migrationState: "switched", storageGeneration: storageGeneration, storageKind: "argo_s3",
            vaultId: vaultId, headRevision: 0)
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    // MARK: Test controls

    var headRevision: Int { locked { account.headRevision } }
    var acceptedRevisions: [Int] { locked { accepted.map(\.revision) } }

    func setWritesPaused(_ paused: Bool) { locked { account.writesPaused = paused } }
    func setStorageGeneration(_ generation: Int) { locked { account.storageGeneration = generation } }
    func setMinFormatVersion(_ version: Int) { locked { account.minFormatVersion = version } }
    /// The next commits fail in the given ways, one fault per call.
    func failCommits(_ faults: [CommitFault]) { locked { commitFaults += faults } }
    func liveItemIds(type: String) -> [String] {
        locked { rows.values.filter { !$0.delta.deleted && $0.delta.itemType == type }.map(\.delta.itemId).sorted() }
    }
    func isDeleted(_ itemId: String) -> Bool? { locked { rows[itemId]?.delta.deleted } }

    // MARK: CatalogClient

    func getAccount() async throws -> VaultAccount {
        locked {
            accountCalls += 1
            return account
        }
    }

    func commitRevision(_ request: VaultCommitRequest) async throws -> VaultCommitResponse {
        try locked {
            commitCalls += 1
            let fault = commitFaults.isEmpty ? nil : commitFaults.removeFirst()
            if fault == .beforeApply { throw VaultCatalogError.network("simulated: request never arrived") }
            if account.minFormatVersion > VaultSyncConstants.clientFormatVersion {
                throw VaultCatalogError.clientUpdateRequired(minFormatVersion: account.minFormatVersion)
            }
            if request.storageGeneration != account.storageGeneration {
                throw VaultCatalogError.staleGeneration(storageGeneration: account.storageGeneration)
            }
            if account.writesPaused { throw VaultCatalogError.writesPaused }
            if var stored = answers[request.operationId] {
                stored.replayed = true
                if fault == .afterApply { throw VaultCatalogError.network("simulated: response lost") }
                return stored
            }
            guard request.expectedPredecessor == account.headRevision, request.revision == account.headRevision + 1 else {
                throw VaultCatalogError.predecessorMismatch(headRevision: account.headRevision)
            }
            for row in request.delta { rows[row.itemId] = Row(delta: row, revision: request.revision) }
            account.headRevision = request.revision
            account.headManifestSha256 = request.manifestSha256
            let response = VaultCommitResponse(committed: true, revision: request.revision, cursor: request.revision, replayed: false)
            answers[request.operationId] = response
            accepted.append(request)
            if fault == .afterApply { throw VaultCatalogError.network("simulated: response lost") }
            return response
        }
    }

    func changes(after cursor: Int, limit: Int) async throws -> VaultChangesPage {
        locked {
            let items = rows.values.filter { $0.revision > cursor }
                .sorted { ($0.revision, $0.delta.itemId) < ($1.revision, $1.delta.itemId) }
                .map {
                    VaultChangeItem(
                        itemId: $0.delta.itemId, itemType: $0.delta.itemType, parentId: $0.delta.parentId,
                        revision: $0.revision, deleted: $0.delta.deleted, createdAtMs: $0.delta.createdAtMs,
                        updatedAtMs: $0.delta.updatedAtMs, segmentKey: $0.delta.segmentKey)
                }
            return VaultChangesPage(items: items, cursor: account.headRevision, headRevision: account.headRevision, hasMore: false)
        }
    }

    private func ref(_ row: Row) -> VaultItemRef {
        VaultItemRef(
            itemId: row.delta.itemId, itemType: row.delta.itemType, parentId: row.delta.parentId,
            entryType: row.delta.entryType, createdAtMs: row.delta.createdAtMs, updatedAtMs: row.delta.updatedAtMs,
            revision: row.revision, segmentKey: row.delta.segmentKey, refs: row.delta.refs,
            thumbnailRef: row.delta.flags["thumbnailRef"]?.stringValue)
    }

    /// Newest first: creation time, then item ID in byte order, both descending.
    private static func newerFirst(_ a: (Int, String), _ b: (Int, String)) -> Bool {
        if a.0 != b.0 { return a.0 > b.0 }
        return b.1.utf8.lexicographicallyPrecedes(a.1.utf8)
    }

    func timeline(type: VaultTimelineType, before: String?, limit: Int) async throws -> VaultTimelinePage {
        locked {
            timelineCalls += 1
            func time(_ row: Row) -> Int {
                type == .conversation ? row.delta.updatedAtMs : row.delta.createdAtMs
            }
            var live = rows.values.filter { !$0.delta.deleted && $0.delta.itemType == type.rawValue }
                .sorted { Self.newerFirst((time($0), $0.delta.itemId), (time($1), $1.delta.itemId)) }
            if let before, let dot = before.firstIndex(of: "."), let ms = Int(before[..<dot]) {
                let id = String(before[before.index(after: dot)...])
                live = live.filter { Self.newerFirst((ms, id), (time($0), $0.delta.itemId)) }
            }
            let size = min(max(limit, 1), VaultSyncConstants.timelinePageSize)
            let page = Array(live.prefix(size))
            let next = live.count > size ? page.last.map { "\(time($0)).\($0.delta.itemId)" } : nil
            return VaultTimelinePage(refs: page.map(ref), next: next, headRevision: account.headRevision)
        }
    }

    func items(ids: [String]) async throws -> [VaultItemRef] {
        locked {
            itemCalls += 1
            return ids.compactMap { rows[$0] }.filter { !$0.delta.deleted }.map(ref)
        }
    }
}
