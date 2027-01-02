import Foundation

/// What the repositories read through, counted. A test asserts on these to
/// prove that a screen does not read the whole library.
struct VaultReadStats: Equatable {
    /// Calls to the catalog timeline route (20 refs each at most).
    var timelinePages = 0
    /// Calls to the catalog items route.
    var itemLookups = 0
    /// Encrypted objects fetched from storage.
    var objectFetches = 0
    /// Encrypted objects served from the disk cache instead.
    var diskCacheHits = 0
    /// Reads of every entry of the account (`fetchAllEntries`).
    var wholeLibraryReads = 0
    /// Reads of the whole resolved vault head.
    var headReads = 0
}

/// One unlocked session of one account on a vault: the read path the vault
/// repositories share, the overlay of changes that are still pending on this
/// device, and the caches.
///
/// Reads go through the catalog (which names the object that holds an item)
/// and then fetch and open only those objects. Writes are staged with the sync
/// engine, so a write returns as soon as it is durable on this device.
/// Decrypted values are kept in memory for the session only and within a
/// bound; encrypted objects are kept on disk within a byte cap.
@MainActor
final class VaultSession {

    static let pageSize = VaultSyncConstants.timelinePageSize

    let uid: String
    let vaultId: String
    let engine: VaultSyncEngine
    private let store: VaultObjectStore
    private let catalog: CatalogClient
    private let keyProvider: @Sendable () throws -> VaultKey
    private let objectCache: VaultEncryptedObjectCache?
    let now: @Sendable () -> Int

    private var readEntries = VaultBoundedCache<String, VaultRecord>(maxCount: 128)
    private var opened = VaultBoundedCache<String, [VaultRecord]>(maxCount: 64)
    private var decoded = VaultBoundedCache<String, Any>(maxCount: 600, maxCost: 16 * (1 << 20))
    private var listeners: [UUID: ([String], Set<String>) -> Void] = [:]
    private var engineToken: UUID?
    private(set) var stats = VaultReadStats()
    private(set) var disposed = false

    init(uid: String, vaultId: String, store: VaultObjectStore, catalog: CatalogClient, engine: VaultSyncEngine,
         key: @escaping @Sendable () throws -> VaultKey, objectCache: VaultEncryptedObjectCache? = nil,
         now: @escaping @Sendable () -> Int = { Int(Date().timeIntervalSince1970 * 1000) }) {
        self.uid = uid
        self.vaultId = vaultId
        self.store = store
        self.catalog = catalog
        self.engine = engine
        self.keyProvider = key
        self.objectCache = objectCache
        self.now = now
    }

    /// Start listening to the engine. Call once after creating the session.
    func start() async {
        guard engineToken == nil else { return }
        engineToken = await engine.onTypedChange { [weak self] ids, types in
            Task { @MainActor in self?.notify(ids, types: types) }
        }
    }

    /// End the session: decrypted values are dropped, streams end, nothing more is read.
    func dispose() async {
        disposed = true
        pages.values.forEach { $0.task.cancel() }
        pages.removeAll()
        latest.removeAll()
        decoded.removeAll()
        readEntries.removeAll()
        opened.removeAll()
        for listener in listeners.values { listener([], []) }
        listeners.removeAll()
        if let engineToken { await engine.removeListener(engineToken) }
    }

    func key() throws -> VaultKey { try keyProvider() }

    func markdownJob(start: Bool) async throws -> VaultJSON {
        guard !disposed, let client = catalog as? URLSessionCatalogClient else { throw VaultCatalogError.vaultMismatch }
        if !start { return try await client.markdownJob() }
        // Staging only reads a pinned cloud revision. Local writes stay queued.
        // Exports and activation still require a fully reconciled journal.
        let account = try await copySource()
        guard !disposed, account.storageKind == "argo_s3" else { throw VaultCatalogError.vaultMismatch }
        try Task.checkCancellation()
        let raw = try key().symmetricKey.withUnsafeBytes { Data($0) }
        return try await client.markdownJob(key: raw)
    }

    func exportAccount() async throws -> VaultAccount {
        guard !disposed, await engine.pendingOperations().isEmpty else { throw VaultError.integrity("Sync pending") }
        return try await copySource()
    }

    private func copySource() async throws -> VaultAccount {
        let a = try await catalog.getAccount()
        guard !disposed, a.isVault, a.vaultId == vaultId, !a.writesPaused, !a.fileMode, a.documentFormat == nil else {
            throw VaultCatalogError.vaultMismatch
        }
        return a
    }

    func resetStats() { stats = VaultReadStats() }
    func countWholeLibraryRead() { stats.wholeLibraryReads += 1 }

    /// Decrypted values held right now, for the bound a test checks.
    var decodedCount: Int { decoded.count }

    // MARK: - Change notifications

    // Home can reuse the graph across tab switches until one of its sources changes.
    private(set) var mapRevision = 0

    private func notify(_ ids: [String], types: Set<String>) {
        guard !disposed else { return }
        if !types.isDisjoint(with: [VaultRecordType.entry, VaultRecordType.conversation, VaultRecordType.messages]) {
            mapRevision &+= 1
        }
        for type in [VaultTimelineType.entry, .conversation] where types.contains(type.rawValue)
            || (type == .conversation && types.contains(VaultRecordType.messages)) {
            pages = pages.filter { $0.key.type != type }
            latest[type] = nil
        }
        for listener in listeners.values { listener(ids, types) }
    }

    /// Called with the IDs of every change until the session ends. Returns a token for `removeObserver`.
    @discardableResult
    func observe(_ handler: @escaping ([String]) -> Void) -> UUID {
        let token = UUID()
        listeners[token] = { ids, _ in if !ids.isEmpty { handler(ids) } }
        return token
    }

    func removeObserver(_ token: UUID) { listeners[token] = nil }

    /// A stream that yields `load()` now and again after every change that
    /// `isRelevant` accepts. It never throws: a failed load is skipped and the
    /// stream stays silent until the next good one.
    func live<T>(types: Set<String> = [], isRelevant: @escaping ([String]) -> Bool,
                 load: @escaping @MainActor () async throws -> T) -> AsyncStream<T> {
        AsyncStream { continuation in
            let token = UUID()
            // A single consumer runs at most one load and retains one trailing refresh.
            let signals = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            listeners[token] = { ids, changed in
                if ids.isEmpty {
                    signals.continuation.finish()
                    continuation.finish()
                } else if (types.isEmpty || !types.isDisjoint(with: changed)), isRelevant(ids) {
                    signals.continuation.yield(())
                }
            }
            signals.continuation.yield(())
            let worker = Task { @MainActor [weak self] in
                for await _ in signals.stream {
                    guard !Task.isCancelled, self?.disposed == false else { break }
                    if let value = try? await load(), !Task.isCancelled, self?.disposed == false {
                        continuation.yield(value)
                    }
                }
            }
            continuation.onTermination = { [weak self] _ in
                worker.cancel()
                signals.continuation.finish()
                Task { @MainActor in self?.listeners[token] = nil }
            }
        }
    }

    // MARK: - Pending overlay

    /// What the staged operations of this device change, on top of what the catalog shows.
    struct Overlay {
        var upserts: [String: VaultJSONObject] = [:]
        var created: [String] = []
        var deleted: Set<String> = []
        var appended: [String: [VaultJSON]] = [:]
    }

    func overlay() async -> Overlay {
        var overlay = Overlay()
        for operation in await engine.pendingOperations() {
            for mutation in operation.mutations {
                switch mutation {
                case .upsert(let upsert):
                    if overlay.deleted.contains(upsert.id) { continue }
                    if upsert.baseRev == nil, overlay.upserts[upsert.id] == nil { overlay.created.append(upsert.id) }
                    if let patch = upsert.patch, let earlier = overlay.upserts[upsert.id] {
                        overlay.upserts[upsert.id] = patch.applied(to: earlier)
                    } else {
                        overlay.upserts[upsert.id] = upsert.result
                    }
                case .delete(let id, _, _):
                    overlay.deleted.insert(id)
                    overlay.upserts[id] = nil
                    overlay.appended[id] = nil
                case .appendMessages(let conversationId, let messages, _):
                    if overlay.deleted.contains(conversationId) { continue }
                    overlay.appended[conversationId, default: []] += messages
                }
            }
        }
        return overlay
    }

    /// A conversation as it will look once its staged turns are committed: the newest turn sets its activity time.
    private func withStagedTurns(_ record: VaultJSONObject, _ pending: Overlay) -> VaultJSONObject {
        guard let id = record["id"]?.stringValue, let turns = pending.appended[id],
              let newest = turns.compactMap({ $0["atMs"]?.safeInt }).max(),
              newest > (record["updatedAtMs"]?.safeInt ?? 0) else { return record }
        var next = record
        next["updatedAtMs"] = .int(newest)
        // Not the stored version any more, so it is never taken from the decoded cache.
        next["rev"] = nil
        return next
    }

    // MARK: - Objects and records

    /// The encrypted bytes of immutable objects: memory is not involved, the disk cache first, then storage in batches.
    private func objects(_ keys: [String]) async throws -> [String: Data] {
        var out: [String: Data] = [:]
        var missing: [String] = []
        for key in keys {
            if let cached = await objectCache?.get(key) {
                out[key] = cached
                stats.diskCacheHits += 1
            } else {
                missing.append(key)
            }
        }
        guard !missing.isEmpty else { return out }
        let fetched: [VaultStoredObject?]
        if let signed = store as? SignedURLVaultObjectStore {
            fetched = try await signed.getMany(missing)
        } else {
            var list: [VaultStoredObject?] = []
            for key in missing { list.append(try await store.get(key)) }
            fetched = list
        }
        stats.objectFetches += missing.count
        for (key, object) in zip(missing, fetched) {
            guard let object else { continue }
            out[key] = object.bytes
            await objectCache?.put(key, object.bytes)
        }
        return out
    }

    /// The records of the objects the given refs name, opened and authenticated.
    private func resolve(_ refs: [VaultItemRef]) async throws -> [String: VaultRecord] {
        guard !refs.isEmpty else { return [:] }
        let dataKey = try key()
        var seen = Set<String>()
        let wanted = refs.map(\.segmentKey).filter { seen.insert($0).inserted && opened.get($0) == nil }
        let bytes = try await objects(wanted)
        for objectKey in wanted {
            guard let data = bytes[objectKey] else { throw VaultError.missingObject(key: objectKey) }
            opened.set(objectKey, try VaultCatalogDelta.openRecordObject(key: dataKey, vaultId: vaultId, objectKey: objectKey, bytes: data))
        }
        var out: [String: VaultRecord] = [:]
        for ref in refs {
            let records = opened.get(ref.segmentKey) ?? []
            // The catalog names the revision; an object can hold an older record of the same item.
            if let record = records.last(where: { $0.id == ref.itemId && $0.rev == ref.revision })
                ?? records.last(where: { $0.id == ref.itemId }), !record.isTombstone {
                if record.type == "entry" { readEntries.set(ref.itemId, record) }
                out[ref.itemId] = record
            }
        }
        return out
    }

    private func lookup(_ ids: [String]) async throws -> [VaultItemRef] {
        guard !ids.isEmpty else { return [] }
        stats.itemLookups += 1
        return try await catalog.items(ids: ids)
    }

    /// Live records by ID, with this device's pending changes applied. Missing and deleted items are left out.
    func records(ids: [String]) async throws -> [String: VaultJSONObject] {
        let pending = await overlay()
        var out: [String: VaultJSONObject] = [:]
        var remote: [String] = []
        var seen = Set<String>()
        for id in ids where seen.insert(id).inserted {
            if pending.deleted.contains(id) { continue }
            if let staged = pending.upserts[id] {
                out[id] = withStagedTurns(staged, pending)
            } else {
                remote.append(id)
            }
        }
        for (id, record) in try await resolve(try await lookup(remote)) { out[id] = withStagedTurns(record.json, pending) }
        return out
    }

    /// Use the same base the engine will rebase against, including pending edits.
    func recordForSave(id: String) async throws -> VaultJSONObject? {
        if await engine.fileMode {
            let staged = await overlay()
            if let draft = staged.upserts[id] { return draft }
            let saved = await engine.savedEntry(id)
            let read = readEntries.get(id)
            return [saved, read].compactMap { $0 }.max(by: { $0.rev < $1.rev })?.json
        }
        guard let snapshot = await engine.snapshot else { return try await record(id: id) }
        let pending = await overlay()
        if pending.deleted.contains(id) { return nil }
        if let staged = pending.upserts[id] { return staged }
        guard let record = snapshot.state.latest[id], !record.isTombstone else { return nil }
        return record.json
    }

    func record(id: String) async throws -> VaultJSONObject? {
        try await records(ids: [id])[id]
    }

    /// One page of at most 20 items of a type, newest first, from the catalog,
    /// with the text of exactly those items resolved in one batch.
    /// `before` is `<createdAtMs>.<itemId>`; nil asks for the first page.
    private struct PageKey: Hashable {
        let type: VaultTimelineType
        let before: String?
    }
    private typealias Page = (records: [VaultJSONObject], next: String?)
    // Bridge an explicit first-page load and the immediately following live subscription.
    // Never reuse a completed page for an explicit read or a whole-library export.
    private var latest: [VaultTimelineType: (expires: ContinuousClock.Instant, page: Page)] = [:]
    private var pages: [PageKey: (id: UUID, task: Task<Page, Error>)] = [:]

    func timelinePage(_ type: VaultTimelineType, before: String?, live: Bool = false) async throws -> (records: [VaultJSONObject], next: String?) {
        guard !disposed else { throw VaultCatalogError.accountChanged }
        if live, before == nil, let recent = latest[type], recent.expires > .now { return recent.page }
        let key = PageKey(type: type, before: before)
        if let pending = pages[key] {
            let page = try await pending.task.value
            guard !disposed else { throw VaultCatalogError.accountChanged }
            return page
        }
        let id = UUID()
        let task = Task { try await self.readPage(type, before: before) }
        pages[key] = (id, task)
        defer { if pages[key]?.id == id { pages[key] = nil } }
        let result = try await task.value
        guard !disposed else { throw VaultCatalogError.accountChanged }
        if before == nil, pages[key]?.id == id {
            latest[type] = (.now.advanced(by: .seconds(1)), result)
        }
        return result
    }

    private func readPage(_ type: VaultTimelineType, before: String?) async throws -> (records: [VaultJSONObject], next: String?) {
        try Task.checkCancellation()
        let dateField = type == .conversation ? "updatedAtMs" : "createdAtMs"
        stats.timelinePages += 1
        let page = try await catalog.timeline(type: type, before: before, limit: Self.pageSize)
        let resolved = try await resolve(page.refs)
        let pending = await overlay()
        var records: [VaultJSONObject] = []
        for ref in page.refs where !pending.deleted.contains(ref.itemId) {
            if let staged = pending.upserts[ref.itemId] {
                records.append(withStagedTurns(staged, pending))
            } else if let record = resolved[ref.itemId] {
                records.append(withStagedTurns(record.json, pending))
            }
        }
        // Items created on this device that the catalog does not list yet are
        // placed on the page whose range holds them, so paging neither skips nor repeats one.
        let listed = Set(page.refs.map(\.itemId))
        let upper = before.flatMap(Self.parseCursor)
        let lower = page.next.flatMap(Self.parseCursor)
        for id in pending.created where !listed.contains(id) {
            guard let staged = pending.upserts[id], staged["t"]?.stringValue == type.rawValue else { continue }
            let position = (staged[dateField]?.safeInt ?? 0, id)
            if let upper, !Self.isNewer(upper, position) { continue }
            if let lower, !Self.isNewer(position, lower) { continue }
            records.append(withStagedTurns(staged, pending))
        }
        records.sort { a, b in
            Self.isNewer((a[dateField]?.safeInt ?? 0, a["id"]?.stringValue ?? ""),
                         (b[dateField]?.safeInt ?? 0, b["id"]?.stringValue ?? ""))
        }
        return (records, page.next)
    }

    /// Catalog order: creation time, then item ID in byte order, both descending.
    private static func isNewer(_ a: (Int, String), _ b: (Int, String)) -> Bool {
        if a.0 != b.0 { return a.0 > b.0 }
        return b.1.utf8.lexicographicallyPrecedes(a.1.utf8)
    }

    private static func parseCursor(_ cursor: String) -> (Int, String)? {
        guard let dot = cursor.firstIndex(of: "."), let ms = Int(cursor[..<dot]) else { return nil }
        return (ms, String(cursor[cursor.index(after: dot)...]))
    }

    /// A conversation and its messages in order (time, then ID), pending turns included.
    func conversation(id: String) async throws -> (conversation: VaultJSONObject, messages: [VaultJSON])? {
        guard let conversation = try await record(id: id), conversation["t"]?.stringValue == VaultRecordType.conversation else {
            return nil
        }
        let pending = await overlay()
        let batchCount = conversation["batchCount"]?.safeInt ?? 0
        // Batches are looked up in the catalog, never through a staged copy of the conversation.
        let batchIds = (0..<batchCount).map { VaultRecord.messagesBatchId(conversationId: id, batch: $0) }
        let batches = try await resolve(try await lookup(batchIds))
        var messages: [VaultJSON] = []
        var seen = Set<String>()
        for batchId in batchIds {
            for message in batches[batchId]?.json["messages"]?.arrayValue ?? [] {
                if let messageId = message["id"]?.stringValue, seen.insert(messageId).inserted { messages.append(message) }
            }
        }
        for message in pending.appended[id] ?? [] {
            if let messageId = message["id"]?.stringValue, seen.insert(messageId).inserted { messages.append(message) }
        }
        messages.sort { a, b in
            let (x, y) = (a["atMs"]?.safeInt ?? 0, b["atMs"]?.safeInt ?? 0)
            if x != y { return x < y }
            return VaultState.codeUnitLess(a["id"]?.stringValue ?? "", b["id"]?.stringValue ?? "")
        }
        return (conversation, messages)
    }

    /// Every live record of a type, from the resolved vault head. For the few
    /// callers that need a whole type the catalog has no listing route for.
    func allRecords(type: String) async throws -> [VaultJSONObject] {
        if await engine.fileMode {
            var cursor = 0
            var ids = Set<String>()
            while true {
                let page = try await catalog.changes(after: cursor, limit: 500)
                for item in page.items where item.itemType == type && !item.deleted { ids.insert(item.itemId) }
                guard page.hasMore && page.cursor > cursor else { break }
                cursor = page.cursor
            }
            let pending = await overlay()
            ids.formUnion(pending.upserts.filter { $0.value["t"]?.stringValue == type }.keys)
            let rows = try await records(ids: Array(ids))
            return rows.keys.sorted(by: VaultState.codeUnitLess).compactMap { rows[$0] }
        }
        stats.headReads += 1
        let head = try await engine.head(fresh: true)
        let pending = await overlay()
        var byId: [String: VaultJSONObject] = [:]
        for record in head.state.liveRecords where record.type == type { byId[record.id] = record.json }
        for (id, staged) in pending.upserts where staged["t"]?.stringValue == type { byId[id] = staged }
        for id in pending.deleted { byId[id] = nil }
        return byId.keys.sorted(by: VaultState.codeUnitLess).compactMap { byId[$0] }
    }

    // MARK: - Decrypted values

    /// Decode once per stored version of a record. A record that is only staged is decoded every time.
    func decode<T>(_ record: VaultJSONObject, _ make: () -> T?) -> T? {
        guard let id = record["id"]?.stringValue, let rev = record["rev"]?.safeInt else { return make() }
        let cacheKey = "\(T.self)|\(id)|\(rev)"
        if let cached = decoded.get(cacheKey) as? T { return cached }
        guard let value = make() else { return nil }
        decoded.set(cacheKey, value, cost: VaultJSON.object(record).encodedString().utf8.count)
        return value
    }

    // MARK: - Media

    /// Decrypted thumbnails for the visible rows, fetched in one batch. A missing or unreadable one is left out.
    func thumbnails(refs: [String]) async throws -> [String: Data] {
        let dataKey = try key()
        var out: [String: Data] = [:]
        var missing: [String] = []
        for ref in Set(refs) {
            if let cached = decoded.get("thumbnail|" + ref) as? Data { out[ref] = cached } else { missing.append(ref) }
        }
        for (ref, container) in try await objects(missing) {
            guard let image = try? VaultMedia.decrypt(container, key: dataKey) else { continue }
            decoded.set("thumbnail|" + ref, image, cost: image.count)
            out[ref] = image
        }
        return out
    }

    /// The decrypted original behind a reference, downloaded when asked for. Not kept in memory.
    func originalMedia(ref: String) async throws -> Data {
        guard VaultRecord.isValidRef(ref) else { throw VaultError.format("Not a media reference") }
        guard let container = try await objects([ref])[ref] else { throw VaultError.missingObject(key: ref) }
        return try VaultMedia.decrypt(container, key: try key())
    }

    // MARK: - Staging

    @discardableResult
    func stage(_ mutations: [VaultMutation]) async throws -> String {
        if disposed { throw VaultCatalogError.accountChanged }
        return try await engine.enqueue(mutations)
    }

    /// Stage a patch of one record made on `base`, the version this device saw.
    @discardableResult
    func stagePatch(_ base: VaultJSONObject, itemType: String, patch: VaultRecordPatch, userText: [String] = [],
                    onDivergence: VaultUpsert.Divergence = .sibling) async throws -> String {
        guard let id = base["id"]?.stringValue else { throw VaultError.format("A record needs an id") }
        let fields = base["fields"]?.objectValue
        return try await stage([.upsert(VaultUpsert(
            id: id, itemType: itemType, baseRev: base["rev"]?.safeInt, result: patch.applied(to: base), patch: patch,
            onDivergence: onDivergence, contentFields: userText,
            baseFields: userText.map { ($0, VaultSealedField(json: fields?[$0])) }))])
    }
}
