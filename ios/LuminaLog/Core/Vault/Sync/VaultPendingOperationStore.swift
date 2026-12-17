import Foundation

// The durable queue of changes that have not reached the vault and the catalog
// yet. It lives on disk in the app's protected container, so it survives a
// relaunch, a crash and a restart of the phone.
//
// Rules this store keeps:
// - Every operation has a stable ID, assigned once when the change is staged
//   and reused by every retry, so a retry can never become a second revision.
// - Every row belongs to one account. The folder is derived from the account,
//   each file names its account, and a store opened for one account cannot
//   list, read, change or remove a row of another. Signing in as someone else
//   removes nothing.
// - An operation leaves the queue only after the catalog accepted it (or the
//   vault head already held everything it wanted), or when the user explicitly
//   discards it. There is no size cap, no age limit and no automatic eviction.
// - Everything stored is already sealed with the data key. No plaintext.

enum VaultOperationState: String {
    /// Staged on this device. Nothing uploaded, or an upload was interrupted before the pointer write.
    case staged
    /// Segments and manifest are stored. The pointer write was about to be sent and may or may not have landed.
    case objectsUploaded
    /// The pointer names this operation's revision: the vault change is committed. The catalog does not know yet.
    case pointerCommitted
    /// The catalog accepted the revision. The row is removed right after.
    case catalogCommitted
}

/// The last pointer write an operation attempted. Written before the pointer request is sent.
struct VaultCommitAttempt: Equatable {
    var baseRevision: Int
    var revision: Int
    var manifestKey: String
    /// Segment objects written for this revision, over every attempt at it.
    var segmentKeys: [String]
    /// The records planned for the revision.
    var records: [VaultRecordDraft]
    var notes: [VaultConflictNote]

    var json: VaultJSON {
        [
            "baseRevision": .int(baseRevision), "revision": .int(revision), "manifestKey": .string(manifestKey),
            "segmentKeys": .array(segmentKeys.map { .string($0) }),
            "records": .array(records.map { .object($0.json) }), "notes": .array(notes.map(\.json)),
        ]
    }

    init(baseRevision: Int, revision: Int, manifestKey: String, segmentKeys: [String], records: [VaultRecordDraft], notes: [VaultConflictNote]) {
        self.baseRevision = baseRevision
        self.revision = revision
        self.manifestKey = manifestKey
        self.segmentKeys = segmentKeys
        self.records = records
        self.notes = notes
    }

    init?(json: VaultJSON?) {
        guard let base = json?["baseRevision"]?.safeInt, let revision = json?["revision"]?.safeInt,
              let manifestKey = json?["manifestKey"]?.stringValue else { return nil }
        self.init(
            baseRevision: base, revision: revision, manifestKey: manifestKey,
            segmentKeys: (json?["segmentKeys"]?.arrayValue ?? []).compactMap(\.stringValue),
            records: (json?["records"]?.arrayValue ?? []).compactMap(\.objectValue).map(VaultRecordDraft.init(json:)),
            notes: (json?["notes"]?.arrayValue ?? []).compactMap(VaultConflictNote.init(json:)))
    }
}

/// What the catalog must be told once the pointer is committed.
struct VaultCommittedRevision: Equatable {
    var storageGeneration: Int
    var expectedPredecessor: Int
    var revision: Int
    var manifestKey: String
    var manifestSha256: String
    var delta: [VaultDeltaRow]

    func request(operationId: String) -> VaultCommitRequest {
        VaultCommitRequest(
            operationId: operationId, storageGeneration: storageGeneration, expectedPredecessor: expectedPredecessor,
            revision: revision, manifestKey: manifestKey, manifestSha256: manifestSha256, delta: delta)
    }

    var json: VaultJSON { request(operationId: "").json }

    init(storageGeneration: Int, expectedPredecessor: Int, revision: Int, manifestKey: String, manifestSha256: String, delta: [VaultDeltaRow]) {
        self.storageGeneration = storageGeneration
        self.expectedPredecessor = expectedPredecessor
        self.revision = revision
        self.manifestKey = manifestKey
        self.manifestSha256 = manifestSha256
        self.delta = delta
    }

    init?(json: VaultJSON?) {
        guard let generation = json?["storageGeneration"]?.safeInt, let predecessor = json?["expectedPredecessor"]?.safeInt,
              let revision = json?["revision"]?.safeInt, let manifestKey = json?["manifestKey"]?.stringValue,
              let sha = json?["manifestSha256"]?.stringValue else { return nil }
        self.init(
            storageGeneration: generation, expectedPredecessor: predecessor, revision: revision, manifestKey: manifestKey,
            manifestSha256: sha, delta: (json?["delta"]?.arrayValue ?? []).compactMap { VaultDeltaRow(json: $0) })
    }
}

struct VaultPendingOperation: Equatable {
    var uid: String
    var operationId: String
    /// Order of staging within the account. Operations are committed in this order.
    var seq: Int
    var createdAtMs: Int
    var vaultId: String
    var storageGeneration: Int
    var state: VaultOperationState
    var mutations: [VaultMutation]
    var absorbed: [String] = []
    /// Keys of already encrypted media staged with the operation. The bytes are files beside the row.
    var objectKeys: [String] = []
    var attempt: VaultCommitAttempt?
    var committed: VaultCommittedRevision?
    var notes: [VaultConflictNote] = []

    var json: VaultJSON {
        [
            "uid": .string(uid), "operationId": .string(operationId), "seq": .int(seq), "createdAtMs": .int(createdAtMs),
            "vaultId": .string(vaultId), "storageGeneration": .int(storageGeneration), "state": .string(state.rawValue),
            "absorbed": .array(absorbed.map { .string($0) }),
            "mutations": .array(mutations.map(\.json)), "objectKeys": .array(objectKeys.map { .string($0) }),
            "attempt": attempt?.json ?? .null, "committed": committed?.json ?? .null, "notes": .array(notes.map(\.json)),
        ]
    }

    init(uid: String, operationId: String, seq: Int, createdAtMs: Int, vaultId: String, storageGeneration: Int,
         state: VaultOperationState, mutations: [VaultMutation], objectKeys: [String] = []) {
        self.uid = uid
        self.operationId = operationId
        self.seq = seq
        self.createdAtMs = createdAtMs
        self.vaultId = vaultId
        self.storageGeneration = storageGeneration
        self.state = state
        self.mutations = mutations
        self.objectKeys = objectKeys
    }

    init?(json: VaultJSON) {
        guard let uid = json["uid"]?.stringValue, let operationId = json["operationId"]?.stringValue,
              let seq = json["seq"]?.safeInt, let vaultId = json["vaultId"]?.stringValue,
              let generation = json["storageGeneration"]?.safeInt,
              let state = VaultOperationState(rawValue: json["state"]?.stringValue ?? ""),
              let rawMutations = json["mutations"]?.arrayValue else { return nil }
        let mutations = rawMutations.compactMap(VaultMutation.init(json:))
        // A row whose mutations cannot all be read is never treated as a smaller change.
        guard mutations.count == rawMutations.count else { return nil }
        self.init(
            uid: uid, operationId: operationId, seq: seq, createdAtMs: json["createdAtMs"]?.safeInt ?? 0,
            vaultId: vaultId, storageGeneration: generation, state: state, mutations: mutations,
            objectKeys: (json["objectKeys"]?.arrayValue ?? []).compactMap(\.stringValue))
        absorbed = (json["absorbed"]?.arrayValue ?? []).compactMap(\.stringValue)
        attempt = VaultCommitAttempt(json: json["attempt"])
        committed = VaultCommittedRevision(json: json["committed"])
        notes = (json["notes"]?.arrayValue ?? []).compactMap(VaultConflictNote.init(json:))
    }
}

enum VaultPendingStoreError: Error, Equatable {
    /// An attempt to remove a change that is not committed and was not explicitly discarded.
    case uncommitted(operationId: String)
    case notFound(operationId: String)
    /// A row on disk could not be read. It is left in place, and the queue stops rather than skip it.
    case unreadable(file: String)
}

actor VaultPendingOperationStore {

    nonisolated let uid: String
    private let root: URL
    private let fileManager = FileManager.default
    private var loaded: [VaultPendingOperation]?

    /// The default location: Application Support, inside the app's data-protected container.
    static func defaultDirectory() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("VaultSync", isDirectory: true)
    }

    init(uid: String, directory: URL) throws {
        guard !uid.isEmpty else { throw VaultError.format("A pending store needs an account") }
        self.uid = uid
        // The folder name does not reveal the account ID to anything that lists the container.
        let folder = String(VaultHash.sha256Hex(Data("argo-vault-pending|\(uid)".utf8)).prefix(32))
        self.root = directory.appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("ops", isDirectory: true), withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
    }

    private func operationURL(_ operation: VaultPendingOperation) -> URL {
        root.appendingPathComponent("ops").appendingPathComponent("\(VaultFormat.pad12(operation.seq))-\(operation.operationId).json")
    }

    private func objectsURL(_ operationId: String) -> URL {
        root.appendingPathComponent("objects", isDirectory: true).appendingPathComponent(operationId, isDirectory: true)
    }

    private func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func persist(_ operation: VaultPendingOperation) throws {
        try write(Data(operation.json.encodedString().utf8), to: operationURL(operation))
    }

    private func load() throws -> [VaultPendingOperation] {
        if let loaded { return loaded }
        let folder = root.appendingPathComponent("ops")
        var out: [VaultPendingOperation] = []
        for name in try fileManager.contentsOfDirectory(atPath: folder.path).sorted() where name.hasSuffix(".json") {
            let data = try Data(contentsOf: folder.appendingPathComponent(name))
            guard let operation = (try? VaultJSON.parse(data)).flatMap(VaultPendingOperation.init(json:)) else {
                throw VaultPendingStoreError.unreadable(file: name)
            }
            // A file of another account never appears in this account's queue.
            guard operation.uid == uid else { continue }
            out.append(operation)
        }
        out.sort { $0.seq < $1.seq }
        // A crash after replacing the first row can leave the original files.
        // The replacement already contains every mutation in staging order.
        let absorbed = Set(out.flatMap(\.absorbed))
        for row in out where absorbed.contains(row.operationId) { try remove(row) }
        out.removeAll { absorbed.contains($0.operationId) }
        loaded = out
        return out
    }

    /// Only combine rows that have never left the device. Uncertain attempts,
    /// media and deletes are boundaries. Preserve separate conflict identities
    /// for repeated user edits. Patches and message appends rebase in order.
    func batch(_ rows: ArraySlice<VaultPendingOperation>) throws -> VaultPendingOperation {
        guard var first = rows.first else { throw VaultSyncEngineError.emptyOperation }
        func eligible(_ row: VaultPendingOperation) -> Bool {
            row.state == .staged && row.attempt == nil && row.objectKeys.isEmpty &&
            row.vaultId == first.vaultId && row.storageGeneration == first.storageGeneration &&
            !row.mutations.contains { if case .delete = $0 { return true }; return false }
        }
        guard eligible(first) else { return first }
        var seen = Set(first.mutations.map(\.itemId))
        var followers: [VaultPendingOperation] = []
        for row in rows.dropFirst() {
            guard eligible(row), first.mutations.count + row.mutations.count <= VaultSyncEngine.maxMutations,
                  !row.mutations.contains(where: {
                      if case .upsert(let edit) = $0 { return !edit.contentFields.isEmpty && seen.contains(edit.id) }
                      return false
                  }) else { break }
            first.mutations += row.mutations
            seen.formUnion(row.mutations.map(\.itemId))
            first.absorbed += [row.operationId] + row.absorbed
            followers.append(row)
        }
        guard !followers.isEmpty else { return first }
        try persist(first)
        loaded = nil
        _ = try load()
        return first
    }

    /// Stage a change. The row and its media are durable when this returns.
    func add(operationId: String = UUID().uuidString.lowercased(), createdAtMs: Int, vaultId: String,
             storageGeneration: Int, mutations: [VaultMutation], objects: [(key: String, bytes: Data)] = []) throws -> VaultPendingOperation {
        var all = try load()
        let operation = VaultPendingOperation(
            uid: uid, operationId: operationId, seq: (all.last?.seq ?? 0) + 1, createdAtMs: createdAtMs, vaultId: vaultId,
            storageGeneration: storageGeneration, state: .staged, mutations: mutations, objectKeys: objects.map(\.key))
        if !objects.isEmpty {
            let folder = objectsURL(operationId)
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            for (index, object) in objects.enumerated() {
                try write(object.bytes, to: folder.appendingPathComponent(String(index)))
            }
        }
        try persist(operation)
        all.append(operation)
        loaded = all
        return operation
    }

    /// This account's operations in staging order.
    func list() throws -> [VaultPendingOperation] { try load() }

    func get(_ operationId: String) throws -> VaultPendingOperation? {
        try load().first { $0.operationId == operationId }
    }

    /// Number of changes that are not in the catalog yet. Ask before signing out when it is not zero.
    func count() throws -> Int { try load().count }

    /// The staged media of an operation, in the order it was given.
    func objects(for operation: VaultPendingOperation) throws -> [(key: String, bytes: Data)] {
        let folder = objectsURL(operation.operationId)
        return try operation.objectKeys.enumerated().map { index, key in
            (key, try Data(contentsOf: folder.appendingPathComponent(String(index))))
        }
    }

    /// Change the progress fields of an operation. Identity, order and mutations never change.
    func update(_ operationId: String, state: VaultOperationState? = nil, attempt: VaultCommitAttempt? = nil,
                committed: VaultCommittedRevision? = nil, notes: [VaultConflictNote]? = nil) throws -> VaultPendingOperation {
        var all = try load()
        guard let index = all.firstIndex(where: { $0.operationId == operationId }) else {
            throw VaultPendingStoreError.notFound(operationId: operationId)
        }
        var next = all[index]
        if let state { next.state = state }
        if let attempt { next.attempt = attempt }
        if let committed { next.committed = committed }
        if let notes { next.notes = notes }
        try persist(next)
        all[index] = next
        loaded = all
        return next
    }

    private func remove(_ operation: VaultPendingOperation) throws {
        try fileManager.removeItem(at: operationURL(operation))
        try? fileManager.removeItem(at: objectsURL(operation.operationId))
        loaded?.removeAll { $0.operationId == operation.operationId }
    }

    /// Remove an operation the catalog accepted. Refuses anything else.
    func complete(_ operationId: String) throws {
        guard let operation = try get(operationId) else { return }
        guard operation.state == .catalogCommitted else { throw VaultPendingStoreError.uncommitted(operationId: operationId) }
        try remove(operation)
    }

    /// Remove an uncommitted operation because the user chose to lose it. The
    /// caller must have asked: this is the only way an uncommitted change leaves the device.
    func discard(_ operationId: String, confirmedByUser: Bool) throws {
        guard confirmedByUser else { throw VaultPendingStoreError.uncommitted(operationId: operationId) }
        if let operation = try get(operationId) { try remove(operation) }
    }

    // MARK: Small values kept beside the queue

    private var metaURL: URL { root.appendingPathComponent("meta.json") }

    private func readMeta() -> VaultJSONObject {
        guard let data = try? Data(contentsOf: metaURL), let object = (try? VaultJSON.parse(data))?.objectValue,
              object["uid"]?.stringValue == uid else { return VaultJSONObject([("uid", .string(uid))]) }
        return object
    }

    func meta(_ name: String) -> VaultJSON? { readMeta()[name] }

    func setMeta(_ name: String, _ value: VaultJSON?) throws {
        var object = readMeta()
        object[name] = value
        try write(Data(VaultJSON.object(object).encodedString().utf8), to: metaURL)
    }

    /// The newest vault state this device accepted for the account, for the rollback check.
    func lastSeen() -> VaultLastSeen? {
        guard let value = meta("lastSeen"), let revision = value["revision"]?.safeInt else { return nil }
        return VaultLastSeen(
            revision: revision, storageGeneration: value["storageGeneration"]?.safeInt,
            manifestSha256: value["manifestSha256"]?.stringValue)
    }

    func setLastSeen(_ seen: VaultLastSeen) throws {
        try setMeta("lastSeen", [
            "revision": .int(seen.revision), "storageGeneration": VaultJSON(optional: seen.storageGeneration),
            "manifestSha256": VaultJSON(optional: seen.manifestSha256),
        ])
    }

    /// The device ID of this install for this account. Created once, then stable.
    func deviceId() throws -> String {
        if let existing = meta("deviceId")?.stringValue { return existing }
        let created = "ios-" + UUID().uuidString.lowercased()
        try setMeta("deviceId", .string(created))
        return created
    }
}
