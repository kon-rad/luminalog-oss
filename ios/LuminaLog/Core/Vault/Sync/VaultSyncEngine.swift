import Foundation

// The sync engine: drains the pending operation queue into the vault and the
// catalog, one operation at a time, in staging order.
//
// One operation goes through three steps, and its progress is written to the
// pending store before each step whose outcome could be lost:
//
//   1. Upload the new immutable objects and the manifest revision. All are new
//      keys written with If-None-Match: *, so repeating the step is harmless.
//   2. Replace the pointer conditionally against the one that was read. This
//      write is the commit. On a conflict the head is read again, the
//      operation is rebased (see VaultMutation.swift) and retried with a new
//      revision number and the same operation ID.
//   3. Submit the revision and its catalog delta to the API. The API stores the
//      answer by operation ID, so repeating the call returns the first answer.
//
// What happens when a step is interrupted or its response is lost:
//
//   after 1  The row says `staged` or `objectsUploaded`. On resume the head is
//            read; the operation is not on it, so it is planned and committed
//            again. A manifest left by the first try is reused when the head is
//            unchanged; otherwise it is an orphan no pointer names.
//   after 2  The row says `objectsUploaded` with the attempted revision. On
//            resume the head is read and searched for that attempt (operation
//            ID of the head manifest, or the attempt's segments further back).
//            Found: the row moves to `pointerCommitted` with the delta rebuilt
//            from the vault, and no second revision is written.
//   after 3  The row says `pointerCommitted`. The same request is sent again
//            and the API answers `replayed`.
//
// On start, and after any failure, the vault head is compared with the catalog
// head. Revisions the catalog lacks are rebuilt from the vault and submitted in
// order, whoever wrote them.
//
// Refusals that mean "stop writing" (stale storage generation, paused writes,
// client too old, a read-only future format, a pointer older than one already
// seen) stop the queue, keep every staged change, and are reported through
// `status` for the UI.

enum VaultSyncBlock: String {
    /// The account moved to another storage generation. Reload the account before writing.
    case staleGeneration
    /// A migration, provider switch or rollback holds writes. Retry later.
    case writesPaused
    /// This build is too old to write to the account.
    case clientUpdateRequired
    /// The vault declares a newer format: it opens read-only.
    case readOnlyFormat
    /// The pointer in storage is older than a revision this device already saw.
    case rollbackDetected
    /// No data key is installed for the session.
    case locked

    /// Blocks that a later attempt cannot clear on its own.
    var isSticky: Bool {
        switch self {
        case .staleGeneration, .clientUpdateRequired, .readOnlyFormat, .rollbackDetected: return true
        case .writesPaused, .locked: return false
        }
    }
}

enum VaultSyncPhase: String {
    case idle, syncing, offline, blocked, error
}

struct VaultSyncStatus: Equatable {
    var phase: VaultSyncPhase = .idle
    /// Set when `phase` is `blocked`.
    var block: VaultSyncBlock?
    /// Changes staged on this device that the catalog has not accepted yet.
    var pending = 0
    /// Extra facts for the message the UI shows. Never content.
    var storageGeneration: Int?
    var minFormatVersion: Int?
    var message: String?
    /// Conflict siblings and recovered copies created since the session started.
    var notes: [VaultConflictNote] = []
}

enum VaultSyncEngineError: Error, Equatable {
    /// The app is locked: no data key for the session.
    case locked
    case emptyOperation
    case tooManyMutations
    case tooManyRecords
    /// The head kept moving, or the catalog could not be brought up to it. The change stays queued.
    case stillBehind(String)
}

/// Collect a sealed commit for one API call, or pass through for legacy stores and recovery.
private final class VaultStepStore: VaultObjectStore, @unchecked Sendable {
    private let inner: VaultObjectStore
    private let beforePointer: ([String]) async throws -> Void
    private var segmentKeys: [String] = []
    private var parts: [(String, Data)] = []
    var rows: [VaultDeltaRow] = []
    var publish: (([(String, Data)], Data, [VaultDeltaRow]) async throws -> String)?

    init(inner: VaultObjectStore, beforePointer: @escaping ([String]) async throws -> Void) {
        self.inner = inner
        self.beforePointer = beforePointer
    }

    func get(_ key: String) async throws -> VaultStoredObject? { try await inner.get(key) }

    func list(prefix: String) async throws -> [String] { try await inner.list(prefix: prefix) }

    @discardableResult
    func put(_ key: String, bytes: Data, condition: VaultPutCondition) async throws -> String {
        if key == VaultFormat.pointerKey {
            try await beforePointer(segmentKeys)
            if let publish { return try await publish(parts, bytes, rows) }
        } else if publish != nil {
            // Large audio goes directly to the account's object storage.
            // Still publish its reference and transcript in a single save.
            if key.hasPrefix("vault/objects/"), bytes.count > 5_000_000 {
                return try await inner.put(key, bytes: bytes, condition: condition)
            }
            // Keep oversized checkpoints outside the JSON body limit.
            if parts.count < 32 && parts.reduce(bytes.count, { $0 + $1.1.count }) <= 6_000_000 {
                parts.append((key, bytes))
                if key.hasPrefix(VaultFormat.segmentPrefix) { segmentKeys.append(key) }
                return ""
            }
            publish = nil
            for (name, data) in parts { try await inner.put(name, bytes: data, condition: .ifNoneMatch) }
        }
        let etag = try await inner.put(key, bytes: bytes, condition: condition)
        if key.hasPrefix(VaultFormat.segmentPrefix) { segmentKeys.append(key) }
        return etag
    }
}

actor VaultSyncEngine {

    static let maxMutations = 200

    nonisolated let uid: String
    nonisolated let vaultId: String
    nonisolated let deviceId: String
    private var storageGeneration: Int
    private let store: VaultObjectStore
    private let catalog: CatalogClient
    private let pending: VaultPendingOperationStore
    private let key: @Sendable () throws -> VaultKey
    private let now: @Sendable () -> Int
    private let maxRebase: Int
    private let autoDrain: Bool

    private(set) var snapshot: VaultSnapshot?
    private var header: VaultHeader?
    private var lastSeen: VaultLastSeen?
    private var lastSeenLoaded = false
    private var queue: [VaultPendingOperation] = []
    private var queueLoaded = false
    private var reconciled = false
    private let metadataOnly: Bool
    private(set) var fileMode = false
    private var entryBases = VaultBoundedCache<String, VaultRecord>(maxCount: 128)
    func savedEntry(_ id: String) -> VaultRecord? { entryBases.get(id) }

    private var supportsCallSave = false
    private var saveClient: URLSessionCatalogClient?
    private var retry: Task<Void, Never>?
    private var retrySeconds = 1
    private var running: Task<VaultSyncStatus, Never>?
    private var rerun = false
    private var disposed = false
    private var current = VaultSyncStatus()
    private var statusListeners: [UUID: @Sendable (VaultSyncStatus) -> Void] = [:]
    private var changeListeners: [UUID: @Sendable ([String], Set<String>) -> Void] = [:]
    private var opened: [(key: String, records: [VaultRecord])] = []
    private var commitWaiters: [String: [CheckedContinuation<[VaultConflictNote]?, Never>]] = [:]

    /// `key` returns the session data key and throws `VaultSyncEngineError.locked` when the app is locked.
    /// `autoDrain` starts a pass as soon as a change is staged; tests turn it off to step through a commit.
    init(uid: String, vaultId: String, storageGeneration: Int, store: VaultObjectStore, catalog: CatalogClient,
         pending: VaultPendingOperationStore, deviceId: String, key: @escaping @Sendable () throws -> VaultKey,
         now: @escaping @Sendable () -> Int = { Int(Date().timeIntervalSince1970 * 1000) },
         maxRebaseAttempts: Int = 8, autoDrain: Bool = true, fileMode: Bool = false, metadataOnly: Bool = false) throws {
        self.metadataOnly = metadataOnly
        guard pending.uid == uid else { throw VaultError.storage("The pending store belongs to another account") }
        self.uid = uid
        self.vaultId = vaultId
        self.storageGeneration = storageGeneration
        self.store = store
        self.catalog = catalog
        self.pending = pending
        self.deviceId = deviceId
        self.key = key
        self.now = now
        self.maxRebase = maxRebaseAttempts
        self.autoDrain = autoDrain
        self.fileMode = fileMode
    }

    // MARK: - Public

    var status: VaultSyncStatus { current }

    /// Called with every status change. Returns a token for `removeListener`.
    @discardableResult
    func onStatus(_ listener: @escaping @Sendable (VaultSyncStatus) -> Void) -> UUID {
        let token = UUID()
        statusListeners[token] = listener
        return token
    }

    /// Called with the IDs of items whose pending or committed state changed.
    @discardableResult
    func onChange(_ listener: @escaping @Sendable ([String]) -> Void) -> UUID {
        let token = UUID()
        changeListeners[token] = { ids, _ in listener(ids) }
        return token
    }

    func onTypedChange(_ listener: @escaping @Sendable ([String], Set<String>) -> Void) -> UUID {
        let token = UUID()
        changeListeners[token] = listener
        return token
    }

    func removeListener(_ token: UUID) {
        statusListeners[token] = nil
        changeListeners[token] = nil
    }

    /// Load the queue left by an earlier session and start draining it.
    @discardableResult
    func start() async -> VaultSyncStatus {
        _ = try? await loadQueue()
        return await drain()
    }

    /// The operations staged on this device, in order. The repositories overlay them on what the catalog shows.
    func pendingOperations() async -> [VaultPendingOperation] {
        (try? await loadQueue()) ?? queue
    }

    @discardableResult
    func loadQueue() async throws -> [VaultPendingOperation] {
        if !queueLoaded {
            queue = try await pending.list()
            queueLoaded = true
            setStatus { $0.pending = queue.count }
        }
        return queue
    }

    /// Stage a change. Returns once the change is durable on this device, with
    /// its operation ID; upload continues in the background. A blocked or
    /// offline engine still stages: the change waits in the queue.
    @discardableResult
    func enqueue(_ mutations: [VaultMutation], objects: [(key: String, bytes: Data)] = []) async throws -> String {
        if disposed { throw VaultCatalogError.accountChanged }
        if mutations.isEmpty { throw VaultSyncEngineError.emptyOperation }
        if mutations.count > Self.maxMutations { throw VaultSyncEngineError.tooManyMutations }
        try await loadQueue()
        // A second offline edit was made on the preceding local draft. Persist
        // its expected version so a restart or lost response cannot change it.
        var mutations = mutations
        if fileMode, mutations.count == 1, case .upsert(var edit) = mutations[0],
           edit.itemType == "entry", edit.patch != nil, edit.baseRev == nil,
           let prior = queue.last(where: { $0.mutations.contains { $0.itemId == edit.id } }),
           prior.mutations.count == 1, case .upsert(let previous) = prior.mutations[0] {
            edit.baseRev = (previous.baseRev ?? 0) + 1
            mutations[0] = .upsert(edit)
        }
        let operation = try await pending.add(
            createdAtMs: now(), vaultId: vaultId, storageGeneration: storageGeneration, mutations: mutations, objects: objects)
        queue.append(operation)
        setStatus { $0.pending = queue.count }
        emitChange(mutations.map(\.itemId), types: Set(mutations.map(\.affectedType)))
        if autoDrain && retry == nil {
            // Collect edits produced by the same action before publishing.
            scheduleDrain(milliseconds: 150)
        }
        return operation.operationId
    }

    /// Returns once the catalog has accepted a staged operation, with the
    /// conflict notes of its commit. Returns nil when the engine stops first:
    /// the operation then commits in a later session. An operation that is no
    /// longer queued has been committed.
    func whenCommitted(_ operationId: String) async -> [VaultConflictNote]? {
        if disposed { return nil }
        if !queue.contains(where: { $0.operationId == operationId || $0.absorbed.contains(operationId) }) { return [] }
        return await withCheckedContinuation { continuation in
            commitWaiters[operationId, default: []].append(continuation)
        }
    }

    /// Run the queue until it is empty or something stops it. Concurrent calls share one run.
    @discardableResult
    func drain() async -> VaultSyncStatus {
        if disposed { return current }
        retry?.cancel()
        retry = nil
        if let running {
            rerun = true
            return await running.value
        }
        let task = Task { () -> VaultSyncStatus in
            repeat {
                self.clearRerun()
                await self.pass()
            } while await self.shouldRerun()
            return await self.finishRun()
        }
        running = task
        return await task.value
    }

    private func clearRerun() { rerun = false }
    private func shouldRerun() -> Bool { rerun && !disposed }
    private func scheduleDrain(milliseconds: Int) {
        retry = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(milliseconds)) } catch { return }
            guard !Task.isCancelled else { return }
            _ = await self?.drain()
        }
    }

    private func finishRun() -> VaultSyncStatus {
        running = nil
        if autoDrain && !disposed && !queue.isEmpty && current.phase == .offline {
            retry?.cancel()
            scheduleDrain(milliseconds: retrySeconds * 1000)
            retrySeconds = min(60, retrySeconds * 2)
        } else if current.phase == .idle { retrySeconds = 1 }
        return current
    }

    /// The account state was loaded again (after `staleGeneration`, or a client
    /// update). Clears a sticky block when the facts behind it changed.
    @discardableResult
    func resume(storageGeneration generation: Int) async -> VaultSyncStatus {
        storageGeneration = generation
        if current.block != .rollbackDetected && current.block != .readOnlyFormat {
            setStatus {
                $0.phase = .idle
                $0.block = nil
                $0.message = nil
            }
        }
        reconciled = false
        snapshot = nil
        return await drain()
    }

    /// The resolved vault head. Reads storage on first use; `fresh` reads it again.
    func head(fresh: Bool = false) async throws -> VaultSnapshot {
        if !fresh, let snapshot { return snapshot }
        return try await readHead()
    }

    /// Compare the vault head with the catalog head and submit what the catalog lacks.
    func reconcile() async throws {
        let account = try await catalog.getAccount()
        guard account.isVault else { throw VaultCatalogError.unavailable(status: 503) }
        if account.storageGeneration != storageGeneration {
            throw VaultCatalogError.staleGeneration(storageGeneration: account.storageGeneration)
        }
        guard metadataOnly == (account.documentFormat != nil),
              !metadataOnly || (account.minFormatVersion == 3 && !account.fileMode && account.vaultId == vaultId)
        else { throw VaultCatalogError.vaultMismatch }
        if account.fileMode {
            guard account.minFormatVersion == 2, account.vaultId == vaultId,
                  let client = catalog as? URLSessionCatalogClient else { throw VaultCatalogError.vaultMismatch }
            if account.writesPaused { throw VaultCatalogError.writesPaused }
            fileMode = true
            saveClient = client
            supportsCallSave = account.supportsCallSave
            reconciled = true
            return
        }
        if fileMode { throw VaultCatalogError.vaultMismatch }
        if !metadataOnly && account.minFormatVersion > VaultSyncConstants.clientFormatVersion {
            throw VaultCatalogError.clientUpdateRequired(minFormatVersion: account.minFormatVersion)
        }
        // The pointer alone answers "is the catalog at the vault head". The whole
        // vault is read only when revisions have to be rebuilt.
        let pointerRevision = try await peekRevision()
        if account.headRevision > pointerRevision {
            throw VaultError.rollback(
                message: "The catalog is at revision \(account.headRevision) but the pointer names revision \(pointerRevision)",
                seenRevision: account.headRevision, foundRevision: pointerRevision)
        }
        // A paused account accepts no write on any route. Checked here, before the
        // first object is uploaded, so a pause never leaves the vault ahead of the catalog.
        if account.writesPaused && (!queue.isEmpty || account.headRevision < pointerRevision) {
            throw VaultCatalogError.writesPaused
        }
        if account.headRevision < pointerRevision {
            let snap = try await readHead()
            let replayed = try await replay(from: account.headRevision + 1, to: snap.revision, snap: snap)
            emitChange(replayed.map(\.itemId), types: Set(replayed.map(\.itemType)))
        }
        supportsCallSave = account.supportsCallSave
        saveClient = account.supportsSave ? catalog as? URLSessionCatalogClient : nil
        reconciled = true
    }

    /// Stop. Staged changes stay in the pending store for the next session of this account.
    func dispose() {
        disposed = true
        retry?.cancel()
        let waiting = commitWaiters.values.flatMap { $0 }
        commitWaiters.removeAll()
        for continuation in waiting { continuation.resume(returning: nil) }
        statusListeners.removeAll()
        changeListeners.removeAll()
        entryBases.removeAll()
        opened.removeAll()
        snapshot = nil
    }

    // MARK: - Status

    private func setStatus(_ change: (inout VaultSyncStatus) -> Void) {
        var next = current
        change(&next)
        guard next != current else { return }
        current = next
        for listener in statusListeners.values { listener(next) }
    }

    private func emitChange(_ itemIds: [String], types: Set<String>) {
        if itemIds.isEmpty { return }
        for listener in changeListeners.values { listener(itemIds, types) }
    }

    private func addNotes(_ notes: [VaultConflictNote]) {
        let fresh = notes.filter { $0.kind != .dropped && !current.notes.contains($0) }
        if !fresh.isEmpty { setStatus { $0.notes += fresh } }
    }

    private func fail(_ error: Error) {
        if disposed { return }
        func block(_ kind: VaultSyncBlock, generation: Int? = nil, minFormat: Int? = nil, message: String? = nil) {
            setStatus {
                $0.phase = .blocked
                $0.block = kind
                $0.storageGeneration = generation
                $0.minFormatVersion = minFormat
                $0.message = message
            }
        }
        func phase(_ phase: VaultSyncPhase, _ message: String) {
            setStatus {
                $0.phase = phase
                $0.block = nil
                $0.message = message
            }
        }
        switch error {
        case VaultCatalogError.accountChanged:
            return
        case VaultCatalogError.staleGeneration(let generation):
            block(.staleGeneration, generation: generation)
        case VaultCatalogError.writesPaused:
            block(.writesPaused)
        case VaultCatalogError.clientUpdateRequired(let minFormat):
            block(.clientUpdateRequired, minFormat: minFormat)
        case VaultError.unsupportedFormatVersion:
            block(.readOnlyFormat)
        case VaultError.rollback(let message, _, _):
            block(.rollbackDetected, message: message)
        case VaultSyncEngineError.locked:
            block(.locked)
        case VaultCatalogError.unavailable, VaultCatalogError.network, VaultSyncEngineError.stillBehind:
            phase(.offline, String(describing: error))
        case VaultCatalogError.storage(_, _, let status) where status == 0 || status >= 500:
            phase(.offline, String(describing: error))
        case VaultCatalogError.http(409, "item_conflict"):
            phase(.error, "This item changed on another device. Your local edit is still saved here.")
        case VaultCatalogError.http(let status, _) where status >= 500 || status == 429 || status == 408:
            phase(.offline, String(describing: error))
        case is URLError:
            phase(.offline, error.localizedDescription)
        default:
            phase(.error, String(describing: error))
        }
    }

    private func inlineObjects(_ op: VaultPendingOperation) -> Bool {
        op.objectKeys.isEmpty || (supportsCallSave && op.objectKeys.count == 1 &&
            op.objectKeys[0].hasPrefix("vault/objects/") && op.mutations.first?.itemId.hasPrefix("live-") == true)
    }

    // MARK: - One pass

    private func pass() async {
        if let block = current.block, block.isSticky { return }
        setStatus {
            $0.phase = .syncing
            $0.block = nil
            $0.message = nil
        }
        do {
            queue = try await pending.list()
            queueLoaded = true
            setStatus { $0.pending = queue.count }
            // The save endpoint checks generation, pause and format under the account lock.
            if !reconciled || queue.contains(where: { saveClient == nil || $0.state != .staged || !inlineObjects($0) }) {
                try await reconcile()
            }
            var remaining = queue[...]
            var conflicts = Set<String>()
            while let first = remaining.first {
                if disposed { return }
                let operation = fileMode || saveClient == nil ? first : try await pending.batch(remaining)
                let absorbed = Set(operation.absorbed)
                remaining = remaining.dropFirst().drop { absorbed.contains($0.operationId) }
                if !absorbed.isEmpty {
                    queue.removeAll { absorbed.contains($0.operationId) }
                    if let index = queue.firstIndex(where: { $0.operationId == operation.operationId }) {
                        queue[index] = operation
                    }
                }
                let ids = operation.mutations.map(\.itemId)
                if !conflicts.isDisjoint(with: ids) {
                    conflicts.formUnion(ids)
                    continue
                }
                do {
                    try await process(operation)
                } catch VaultCatalogError.http(409, "item_conflict") where fileMode {
                    conflicts.formUnion(ids)
                }
            }
            if !conflicts.isEmpty { throw VaultCatalogError.http(status: 409, code: "item_conflict") }
            if !disposed {
                setStatus {
                    $0.phase = .idle
                    $0.block = nil
                    $0.message = nil
                }
            }
        } catch {
            // Whatever went wrong, the next pass compares vault and catalog again.
            reconciled = false
            fail(error)
        }
    }

    // Read only the affected records. A single entry upsert already carries
    // the complete edited record and the version the editor opened.
    private func publishFiles(_ op: VaultPendingOperation, client: URLSessionCatalogClient) async throws {
        guard op.storageGeneration == storageGeneration, op.state == .staged else {
            throw VaultCatalogError.staleGeneration(storageGeneration: storageGeneration)
        }
        let dataKey = try key()
        var versions: [String: Int] = [:]
        var drafts: [VaultRecordDraft] = []
        if op.mutations.count == 1, case .upsert(let edit) = op.mutations[0],
           edit.itemType == VaultRecordType.entry, edit.baseRev != nil || edit.patch == nil {
            versions[edit.id] = edit.baseRev ?? 0
            drafts = [VaultRecordDraft(json: edit.result)]
        } else {
            var state = VaultState()
            func read(_ ids: [String]) async throws {
                for ref in try await client.items(ids: ids) {
                    let rows = try await records(of: ref.segmentKey, expectedSha256: nil)
                    guard let row = rows.first(where: { $0.id == ref.itemId && $0.rev == ref.revision }) else {
                        throw VaultError.integrity("Catalog and item disagree")
                    }
                    versions[row.id] = row.rev
                    try state.apply([row])
                }
            }
            var ids = Set(op.mutations.map(\.itemId))
            for case .upsert(let edit) in op.mutations where edit.itemType == "conversation" &&
                edit.id.hasPrefix("live-") && edit.baseRev == nil && edit.patch == nil {
                ids.remove(edit.id)
            }
            try await read(Array(ids))
            var children: [String] = []
            for row in state.liveRecords where row.type == "conversation" {
                children += (0..<(row.batchCount ?? 0)).map { VaultRecord.messagesBatchId(conversationId: row.id, batch: $0) }
                children.append(VaultRecord.chunkMapId(conversationId: row.id))
            }
            try await read(children)
            let plan = VaultPlanning.rebase(state: state, headRevision: versions.values.max() ?? 0,
                                            operationId: op.operationId, mutations: op.mutations)
            guard !plan.notes.contains(where: { $0.newItemId != nil }) else {
                throw VaultCatalogError.http(status: 409, code: "item_conflict")
            }
            drafts = plan.records
        }
        var files: [VaultJSON] = []
        var saved: [VaultRecord] = []
        for draft in drafts {
            guard let id = draft.id else { throw VaultError.format("Missing item ID") }
            let base = versions[id] ?? 0
            var json = draft.json
            json["rev"] = .int(base + 1)
            let record = try VaultRecord(validating: .object(json))
            let digest = VaultHash.sha256Hex(Data(id.utf8))
            let envelope = try dataKey.sealEnvelope(VaultJSON.object(json).encodedString(),
                aad: "item|\(vaultId)|\(digest)|\(base + 1)")
            files.append(["base": .int(base), "row": VaultCatalogDelta.row(for: record, segmentKey: "").json,
                          "envelope": VaultEnvelope.json(envelope)])
            saved.append(record)
        }
        if !files.isEmpty {
            var audio: [VaultJSON] = []
            for (name, bytes) in try await pending.objects(for: op) {
                if bytes.count <= 5_000_000 && inlineObjects(op) {
                    audio.append(["key": .string(name), "data": .string(bytes.base64EncodedString())])
                } else {
                    do { try await store.put(name, bytes: bytes, condition: .ifNoneMatch) }
                    catch VaultError.preconditionFailed {
                        guard try await store.get(name)?.bytes == bytes else { throw VaultError.integrity("Media changed") }
                    }
                }
            }
            try await client.saveFiles(["operationId": .string(op.operationId), "vaultId": .string(vaultId),
                "storageGeneration": .int(storageGeneration), "files": .array(files), "objects": .array(audio)])
            for record in saved where record.itemType == "entry" { entryBases.set(record.id, record) }
        }
        try await finish(pending.update(op.operationId, state: .catalogCommitted))
    }

    private func process(_ operation: VaultPendingOperation) async throws {
        var op = operation
        if op.vaultId != vaultId {
            // Staged for a vault this account no longer has. It is kept, and never written into another vault.
            throw VaultCatalogError.staleGeneration(storageGeneration: storageGeneration)
        }
        if fileMode, op.state != .catalogCommitted, let client = saveClient {
            try await publishFiles(op, client: client)
            return
        }
        if op.state == .staged || op.state == .objectsUploaded {
            guard let next = try await commitToVault(op) else { return }
            op = next
        } else if op.state == .pointerCommitted, op.committed?.storageGeneration != storageGeneration {
            // Committed to a vault of another storage generation. Never replay that here.
            throw VaultCatalogError.staleGeneration(storageGeneration: storageGeneration)
        }
        if op.state == .pointerCommitted, let committed = op.committed {
            try await sendRevision(operationId: op.operationId, committed: committed)
            op = try await pending.update(op.operationId, state: .catalogCommitted)
        }
        try await finish(op)
    }

    private func finish(_ op: VaultPendingOperation) async throws {
        try await pending.complete(op.operationId)
        queue.removeAll { $0.operationId == op.operationId }
        addNotes(op.notes)
        setStatus { $0.pending = queue.count }
        var ids = op.mutations.map(\.itemId)
        ids += (op.committed?.delta ?? []).map(\.itemId)
        var seen = Set<String>()
        let types = Set(op.mutations.map(\.affectedType)).union((op.committed?.delta ?? []).map(\.itemType))
        emitChange(ids.filter { seen.insert($0).inserted }, types: types)
        let waiting = ([op.operationId] + op.absorbed).flatMap { commitWaiters.removeValue(forKey: $0) ?? [] }
        for continuation in waiting { continuation.resume(returning: op.notes) }
    }

    // MARK: - Steps 1 and 2

    private func loadLastSeen() async {
        if !lastSeenLoaded {
            lastSeen = await pending.lastSeen()
            lastSeenLoaded = true
        }
    }

    private func readHead() async throws -> VaultSnapshot {
        let dataKey = try key()
        await loadLastSeen()
        let snap = try await VaultStorage.read(store: store, key: dataKey, lastSeen: lastSeen)
        guard snap.header.vaultId == vaultId else { throw VaultCatalogError.vaultMismatch }
        try await accept(snap)
        return snap
    }

    /// The revision the pointer in storage names, refused when older than one already seen.
    private func peekRevision() async throws -> Int {
        let dataKey = try key()
        let vaultHeader: VaultHeader
        if let header {
            vaultHeader = header
        } else {
            vaultHeader = try await VaultStorage.readHeader(store: store)
            try VaultCodec.verifyKeyCheck(key: dataKey, header: vaultHeader)
            guard vaultHeader.vaultId == vaultId else { throw VaultCatalogError.vaultMismatch }
            header = vaultHeader
        }
        await loadLastSeen()
        var revision = 0
        if let stored = try await store.get(VaultFormat.pointerKey) {
            revision = try VaultCodec.openPointer(key: dataKey, bytes: stored.bytes, header: vaultHeader).revision
        }
        if let lastSeen, revision < lastSeen.revision {
            throw VaultError.rollback(
                message: "The pointer names revision \(revision), older than revision \(lastSeen.revision) seen before",
                seenRevision: lastSeen.revision, foundRevision: revision)
        }
        return revision
    }

    private func accept(_ snap: VaultSnapshot) async throws {
        snapshot = snap
        guard snap.pointer != nil else { return }
        let seen = snap.lastSeen
        if lastSeen?.revision != seen.revision || lastSeen?.manifestSha256 != seen.manifestSha256 {
            lastSeen = seen
            lastSeenLoaded = true
            try await pending.setLastSeen(seen)
        }
    }

    /// Whether the pointer write this operation last attempted is part of the head.
    private func landed(_ snap: VaultSnapshot, _ op: VaultPendingOperation) -> Bool {
        guard let attempt = op.attempt, let manifest = snap.manifest, snap.revision >= attempt.revision else { return false }
        if snap.revision == attempt.revision { return manifest.operationId == op.operationId }
        if (manifest.checkpoint?.revision ?? 0) < attempt.revision {
            // Segments of that revision are still listed. Ours have random names.
            return manifest.segments.contains { $0.firstRevision == attempt.revision && attempt.segmentKeys.contains($0.key) }
        }
        // Folded into a checkpoint: look for a record of that revision that is ours.
        return attempt.records.contains { draft in
            guard let id = draft.id, let held = snap.state.latest[id] else { return false }
            return held.rev == attempt.revision && VaultPlanning.sameDraft(held.json, draft.json)
        }
    }

    private func recordAttempt(_ operationId: String, _ attempt: VaultCommitAttempt) async throws {
        _ = try await pending.update(operationId, state: .objectsUploaded, attempt: attempt)
    }

    /// Returns a completed save, a pointer awaiting catalog replay, or nil for a no-op.
    private func commitToVault(_ operation: VaultPendingOperation) async throws -> VaultPendingOperation? {
        var op = operation
        let dataKey = try key()
        // An attempt whose outcome is unknown is settled against a fresh head first.
        var snap = op.state == .objectsUploaded ? try await readHead() : try await head()
        for _ in 0..<maxRebase {
            if let attempt = op.attempt, landed(snap, op) {
                return try await markPointerCommitted(op, snap: snap, revision: attempt.revision)
            }
            let plan = VaultPlanning.rebase(
                state: snap.state, headRevision: snap.revision, operationId: op.operationId, mutations: op.mutations)
            if plan.records.isEmpty {
                // The head already holds everything this operation wanted.
                op = try await pending.update(op.operationId, state: .catalogCommitted, notes: plan.notes)
                try await finish(op)
                return nil
            }
            if plan.records.count > VaultSyncConstants.maxDeltaRows { throw VaultSyncEngineError.tooManyRecords }

            let revision = snap.revision + 1
            let earlier = op.attempt?.revision == revision ? (op.attempt?.segmentKeys ?? []) : []
            let base = snap
            let operationId = op.operationId
            let manifestKey = try VaultFormat.manifestKey(revision: revision, operationId: operationId)
            let stepStore = VaultStepStore(inner: store) { [weak self] segmentKeys in
                // Recorded before the pointer request leaves, so a lost response can be settled later.
                var seen = Set<String>()
                try await self?.recordAttempt(operationId, VaultCommitAttempt(
                    baseRevision: base.revision, revision: revision, manifestKey: manifestKey,
                    segmentKeys: (earlier + segmentKeys).filter { seen.insert($0).inserted },
                    records: plan.records, notes: plan.notes))
            }
            if let saveClient, op.state == .staged, inlineObjects(op) {
                let generation = storageGeneration
                stepStore.publish = { parts, pointer, rows in
                    guard let manifest = parts.last, manifest.0 == manifestKey else { throw VaultError.missingObject(key: manifestKey) }
                    let commit = VaultCommitRequest(
                        operationId: operationId, storageGeneration: generation, expectedPredecessor: base.revision,
                        revision: revision, manifestKey: manifestKey, manifestSha256: VaultHash.sha256Hex(manifest.1), delta: rows)
                    do {
                        return try await saveClient.save(commit, objects: parts, pointer: pointer, ifMatch: base.pointerEtag)
                    } catch VaultCatalogError.predecessorMismatch {
                        throw VaultError.preconditionFailed(key: VaultFormat.pointerKey, status: 412)
                    }
                }
            }
            let result = try await VaultStorage.commit(
                store: stepStore, key: dataKey, base: snap,
                input: VaultCommitInput(
                    records: plan.records, operationId: op.operationId, deviceId: deviceId, committedAtMs: now(),
                    objects: try await pending.objects(for: op), storageGeneration: storageGeneration),
                onSegment: { key, records in
                    if stepStore.publish != nil {
                        stepStore.rows += records.map { VaultCatalogDelta.row(for: $0, segmentKey: key) }
                    }
                })
            if let stored = try await pending.get(op.operationId) { op = stored }
            switch result {
            case .committed(_, let committed):
                try await accept(committed)
                if stepStore.publish != nil {
                    return try await pending.update(operationId, state: .catalogCommitted, notes: plan.notes)
                }
                return try await markPointerCommitted(op, snap: committed, revision: revision)
            case .conflict:
                // Another writer replaced the pointer first. Read the new head and rebase.
                snap = try await readHead()
            }
        }
        throw VaultSyncEngineError.stillBehind("The vault head kept moving; the change stays queued")
    }

    private func markPointerCommitted(_ op: VaultPendingOperation, snap: VaultSnapshot, revision: Int) async throws -> VaultPendingOperation {
        let manifestKey: String
        let sha256: String
        if snap.revision == revision, let pointer = snap.pointer {
            manifestKey = pointer.manifestKey
            sha256 = pointer.manifestSha256
        } else {
            manifestKey = try VaultFormat.manifestKey(revision: revision, operationId: op.operationId)
            guard let stored = try await store.get(manifestKey) else { throw VaultError.missingObject(key: manifestKey) }
            sha256 = VaultHash.sha256Hex(stored.bytes)
        }
        let committed = VaultCommittedRevision(
            storageGeneration: snap.storageGeneration, expectedPredecessor: revision - 1, revision: revision,
            manifestKey: manifestKey, manifestSha256: sha256, delta: try await deltaForRevision(snap, revision))
        let next = try await pending.update(
            op.operationId, state: .pointerCommitted, committed: committed, notes: op.attempt?.notes ?? [])
        if let index = queue.firstIndex(where: { $0.operationId == next.operationId }) { queue[index] = next }
        addNotes(next.notes)
        return next
    }

    // MARK: - Step 3 and replay

    private func records(of objectKey: String, expectedSha256: String?) async throws -> [VaultRecord] {
        if let cached = opened.first(where: { $0.key == objectKey }) { return cached.records }
        guard let stored = try await store.get(objectKey) else { throw VaultError.missingObject(key: objectKey) }
        let records = try VaultCatalogDelta.openRecordObject(
            key: try key(), vaultId: vaultId, objectKey: objectKey, bytes: stored.bytes, expectedSha256: expectedSha256)
        if opened.count >= 16 { opened.removeFirst() }
        opened.append((objectKey, records))
        return records
    }

    /// The catalog rows of one revision, rebuilt from the vault.
    private func deltaForRevision(_ snap: VaultSnapshot, _ revision: Int) async throws -> [VaultDeltaRow] {
        guard let manifest = snap.manifest else { return [] }
        var rows: [String: VaultDeltaRow] = [:]
        var order: [String] = []
        func set(_ row: VaultDeltaRow) {
            if rows[row.itemId] == nil { order.append(row.itemId) }
            rows[row.itemId] = row
        }
        if let checkpoint = manifest.checkpoint, checkpoint.revision >= revision {
            // Only the records that are still the latest survive in a checkpoint. A
            // superseded one is covered by the row of the revision that replaced it.
            for record in snap.state.checkpointRecords where record.rev == revision {
                set(VaultCatalogDelta.row(for: record, segmentKey: checkpoint.key))
            }
        }
        for segment in manifest.segments where segment.firstRevision <= revision && segment.lastRevision >= revision {
            for record in try await records(of: segment.key, expectedSha256: segment.sha256) where record.rev == revision {
                set(VaultCatalogDelta.row(for: record, segmentKey: segment.key))
            }
        }
        return order.compactMap { rows[$0] }
    }

    private func sendRevision(operationId: String, committed: VaultCommittedRevision) async throws {
        for _ in 0..<3 {
            do {
                _ = try await catalog.commitRevision(committed.request(operationId: operationId))
                return
            } catch VaultCatalogError.predecessorMismatch(let headRevision) {
                // The catalog already holds this revision: another client replayed it.
                if headRevision >= committed.revision { return }
                // The catalog is behind: an earlier revision never reached it. Rebuild it from the vault.
                let snap = try await head(fresh: snapshot == nil || (snapshot?.revision ?? 0) < committed.revision)
                _ = try await replay(from: headRevision + 1, to: committed.revision - 1, snap: snap)
            }
        }
        throw VaultSyncEngineError.stillBehind("The catalog could not be brought up to the vault head")
    }

    private static func isUUID(_ text: String) -> Bool {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.map(\.count) == [8, 4, 4, 4, 12] else { return false }
        return parts.allSatisfy { $0.allSatisfy(\.isHexDigit) }
    }

    /// Submit revisions `from...to` to the catalog, in order, from what the vault
    /// holds. Returns the IDs of the items named.
    ///
    /// A revision's own operation ID and manifest hash are known for the head
    /// (from the pointer and its manifest) and for revisions this device wrote
    /// (from the pending store). For any other revision they cannot be read back:
    /// storage has no list operation and the manifest key contains the operation
    /// ID. Such a revision is submitted under an operation ID derived from the
    /// vault, generation and revision, so two clients replaying it agree, with the
    /// manifest key prefix of the revision and the hash the next manifest recorded
    /// when that is the head (`unknown` otherwise).
    private func replay(from: Int, to: Int, snap: VaultSnapshot) async throws -> [VaultDeltaRow] {
        var touched: [VaultDeltaRow] = []
        guard from <= to else { return [] }
        for revision in from...to {
            let delta = try await deltaForRevision(snap, revision)
            let derived = VaultPlanning.derivedUUID("argo-vault-replay|\(vaultId)|\(snap.storageGeneration)|\(revision)")
            let request: VaultCommitRequest
            if let own = queue.first(where: { $0.committed?.revision == revision && $0.committed?.storageGeneration == snap.storageGeneration }),
               let committed = own.committed {
                request = committed.request(operationId: own.operationId)
            } else if revision == snap.revision, let pointer = snap.pointer, let manifest = snap.manifest {
                request = VaultCommitRequest(
                    // The API takes a UUID. Every Argo client uses one; anything else is mapped to a stable UUID.
                    operationId: Self.isUUID(manifest.operationId) ? manifest.operationId : derived,
                    storageGeneration: snap.storageGeneration, expectedPredecessor: revision - 1, revision: revision,
                    manifestKey: pointer.manifestKey, manifestSha256: pointer.manifestSha256, delta: delta)
            } else {
                let previous = snap.manifest?.previous
                request = VaultCommitRequest(
                    operationId: derived, storageGeneration: snap.storageGeneration, expectedPredecessor: revision - 1,
                    revision: revision, manifestKey: VaultFormat.manifestRevisionPrefix(revision) + "unknown",
                    manifestSha256: revision == snap.revision - 1 ? (previous?.manifestSha256 ?? "unknown") : "unknown",
                    delta: delta)
            }
            do {
                _ = try await catalog.commitRevision(request)
            } catch VaultCatalogError.predecessorMismatch(let headRevision) where headRevision >= revision {
                // Another client submitted it in the meantime.
            }
            touched += delta
        }
        return touched
    }
}
