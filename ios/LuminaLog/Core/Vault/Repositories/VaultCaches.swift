import Foundation

/// A least-recently-used cache with a count limit and a cost limit. Held in
/// memory only: what it stores is gone when the session ends.
struct VaultBoundedCache<Key: Hashable, Value> {
    private var values: [Key: (value: Value, cost: Int)] = [:]
    private var order: [Key] = []
    private(set) var totalCost = 0
    let maxCount: Int
    let maxCost: Int

    init(maxCount: Int, maxCost: Int = .max) {
        self.maxCount = max(1, maxCount)
        self.maxCost = maxCost
    }

    var count: Int { values.count }

    mutating func get(_ key: Key) -> Value? {
        guard let found = values[key] else { return nil }
        order.removeAll { $0 == key }
        order.append(key)
        return found.value
    }

    mutating func set(_ key: Key, _ value: Value, cost: Int = 1) {
        remove(key)
        // A value larger than the whole budget is not kept at all.
        guard cost <= maxCost else { return }
        values[key] = (value, cost)
        order.append(key)
        totalCost += cost
        while values.count > maxCount || totalCost > maxCost, let oldest = order.first { remove(oldest) }
    }

    mutating func remove(_ key: Key) {
        guard let found = values.removeValue(forKey: key) else { return }
        totalCost -= found.cost
        order.removeAll { $0 == key }
    }

    mutating func removeAll() {
        values.removeAll()
        order.removeAll()
        totalCost = 0
    }
}

/// Encrypted vault objects on disk, exactly as storage holds them, with a byte
/// cap. Only immutable objects are kept (segments, checkpoints, media), so an
/// entry can never be stale. Nothing here is readable without the data key.
/// The folder belongs to one account; another account gets another folder.
actor VaultEncryptedObjectCache {

    static let defaultMaxBytes = 64 * (1 << 20)

    private let folder: URL
    private let maxBytes: Int
    private let fileManager = FileManager.default

    /// The default location: Caches, which the system may empty under storage pressure.
    static func defaultDirectory() throws -> URL {
        try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("VaultObjects", isDirectory: true)
    }

    init(uid: String, directory: URL, maxBytes: Int = VaultEncryptedObjectCache.defaultMaxBytes) throws {
        let name = String(VaultHash.sha256Hex(Data("argo-vault-objects|\(uid)".utf8)).prefix(32))
        folder = directory.appendingPathComponent(name, isDirectory: true)
        self.maxBytes = maxBytes
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
    }

    static func isCacheable(_ key: String) -> Bool {
        key.hasPrefix(VaultFormat.segmentPrefix) || key.hasPrefix(VaultFormat.checkpointPrefix)
            || !key.hasPrefix("vault/") || key.hasPrefix(VaultFormat.objectPrefix)
    }

    private func url(_ key: String) -> URL {
        folder.appendingPathComponent(VaultHash.sha256Hex(Data(key.utf8)))
    }

    func get(_ key: String) -> Data? {
        let file = url(key)
        guard let data = try? Data(contentsOf: file) else { return nil }
        // Reading refreshes the entry, so eviction removes what was used longest ago.
        try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        return data
    }

    func put(_ key: String, _ bytes: Data) {
        guard Self.isCacheable(key), bytes.count <= maxBytes else { return }
        try? bytes.write(to: url(key), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        trim()
    }

    /// Bytes on disk right now.
    func totalBytes() -> Int { entries().reduce(0) { $0 + $1.size } }

    func removeAll() {
        for entry in entries() { try? fileManager.removeItem(at: entry.url) }
    }

    private func entries() -> [(url: URL, size: Int, used: Date)] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        let files = (try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)) ?? []
        return files.compactMap { file in
            guard let values = try? file.resourceValues(forKeys: Set(keys)), let size = values.fileSize else { return nil }
            return (file, size, values.contentModificationDate ?? .distantPast)
        }
    }

    private func trim() {
        var all = entries().sorted { $0.used < $1.used }
        var total = all.reduce(0) { $0 + $1.size }
        while total > maxBytes, !all.isEmpty {
            let oldest = all.removeFirst()
            try? fileManager.removeItem(at: oldest.url)
            total -= oldest.size
        }
    }
}
