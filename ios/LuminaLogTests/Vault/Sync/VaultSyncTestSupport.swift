import XCTest
@testable import LuminaLog

/// A store that fails chosen writes once: before the write reaches storage, or
/// after it was applied (a lost response).
actor FaultyVaultStore: VaultObjectStore {
    enum Mode {
        case before
        case after
    }

    private let inner: VaultObjectStore
    private var faults: [(prefix: String, mode: Mode)] = []
    private(set) var puts: [String] = []

    init(_ inner: VaultObjectStore) {
        self.inner = inner
    }

    /// The next put of a key with this prefix fails in the given way.
    func failNextPut(prefix: String, _ mode: Mode) {
        faults.append((prefix, mode))
    }

    func get(_ key: String) async throws -> VaultStoredObject? { try await inner.get(key) }

    func list(prefix: String) async throws -> [String] { try await inner.list(prefix: prefix) }

    @discardableResult
    func put(_ key: String, bytes: Data, condition: VaultPutCondition) async throws -> String {
        let fault = faults.firstIndex { key.hasPrefix($0.prefix) }.map { faults.remove(at: $0) }
        if fault?.mode == .before { throw VaultCatalogError.network("simulated: request never arrived") }
        let etag = try await inner.put(key, bytes: bytes, condition: condition)
        puts.append(key)
        if fault?.mode == .after { throw VaultCatalogError.network("simulated: response lost") }
        return etag
    }
}

/// A thread-safe box for values captured by `@Sendable` closures in tests.
final class TestBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }

    func update(_ change: (inout Value) -> Void) {
        lock.lock()
        change(&stored)
        lock.unlock()
    }
}

/// One simulated install of the app: its own pending store folder, the shared storage and catalog.
struct VaultTestDevice {
    let engine: VaultSyncEngine
    let pending: VaultPendingOperationStore
    let store: FaultyVaultStore
    let directory: URL
}

/// One vault in memory with a fake catalog, and as many devices as a test needs.
final class VaultSyncHarness {
    let key = try! VaultKey(rawBytes: Data((0..<32).map { UInt8(($0 * 7 + 3) % 256) }))
    let storage = InMemoryVaultObjectStore()
    let root: URL
    let uid: String
    private(set) var vaultId = ""
    private(set) var catalog: MockCatalogClient!
    private let clock = TestBox(1_765_800_000_000)

    init(uid: String = "alice") async throws {
        self.uid = uid
        root = FileManager.default.temporaryDirectory.appendingPathComponent("vault-sync-" + UUID().uuidString, isDirectory: true)
        let snapshot = try await VaultStorage.createVault(
            store: storage, key: key, createdAtMs: 1_765_800_000_000,
            keySlots: [VaultFormat.recoverySlot: VaultCodec.wrapForRecoveryCode(key: key, recoveryCode: "ABCD-2345")])
        vaultId = snapshot.header.vaultId
        catalog = MockCatalogClient(vaultId: vaultId)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    /// A strictly increasing clock in milliseconds.
    func tick() -> Int {
        clock.update { $0 += 1000 }
        return clock.value
    }

    /// A device by name. Asking for the same name again is a relaunch: a new
    /// engine and a new pending store object over the same folder.
    func device(_ name: String, account: String? = nil, storageGeneration: Int = 1, maxRebaseAttempts: Int = 8) async throws -> VaultTestDevice {
        let directory = root.appendingPathComponent(name, isDirectory: true)
        let pending = try VaultPendingOperationStore(uid: account ?? uid, directory: directory)
        let store = FaultyVaultStore(storage)
        let key = self.key
        let clock = self.clock
        let engine = try VaultSyncEngine(
            uid: account ?? uid, vaultId: vaultId, storageGeneration: storageGeneration, store: store, catalog: catalog,
            pending: pending, deviceId: try await pending.deviceId(), key: { key },
            now: { clock.update { $0 += 1 }; return clock.value },
            maxRebaseAttempts: maxRebaseAttempts, autoDrain: false)
        return VaultTestDevice(engine: engine, pending: pending, store: store, directory: directory)
    }

    func seal(_ text: String, _ aad: String) throws -> VaultSealedField { try key.seal(text, aad: aad) }

    func open(_ field: VaultSealedField?) throws -> String {
        try key.open(try XCTUnwrap(field))
    }

    /// A new text entry as the repositories write it.
    func createEntry(_ id: String, title: String, content: String, at ms: Int? = nil) throws -> VaultMutation {
        let at = ms ?? tick()
        var draft = VaultRecordDraft.entry(
            id: id, createdAtMs: at, updatedAtMs: at, entryType: "text",
            fields: [("title", try seal(title, "journals.title")), ("content", try seal(content, "journals.content"))],
            wordCount: content.split(separator: " ").count)
        draft.json["graph"] = ["incarnation": .string(UUID().uuidString.lowercased()), "generation": 1]
        return .upsert(VaultUpsert(
            id: id, itemType: "entry", baseRev: nil, result: draft.json, patch: nil, onDivergence: .sibling,
            contentFields: ["title", "content"]))
    }

    /// A content edit made on the record `base` (what the editing device saw).
    func editEntry(_ base: VaultRecord, content: String) throws -> VaultMutation {
        var patch = VaultRecordPatch()
        patch.fields = [("content", try seal(content, "journals.content"))]
        patch.set = VaultJSONObject([("updatedAtMs", .int(tick()))])
        patch.bumpGraphGeneration = true
        return .upsert(VaultUpsert(
            id: base.id, itemType: "entry", baseRev: base.rev, result: patch.applied(to: base.json), patch: patch,
            onDivergence: .sibling, contentFields: ["content"], baseFields: [("content", base.field("content"))]))
    }

    /// The vault as storage holds it right now, read without any client state.
    func vault() async throws -> VaultSnapshot {
        try await VaultStorage.read(store: storage, key: key)
    }
}
