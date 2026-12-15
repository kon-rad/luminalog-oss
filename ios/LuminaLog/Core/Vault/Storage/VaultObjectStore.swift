import Foundation

/// One stored object with the entity tag the store reported for it.
struct VaultStoredObject: Equatable {
    let bytes: Data
    /// Opaque entity tag, passed back unchanged as `.ifMatch`.
    let etag: String
}

enum VaultPutCondition: Equatable {
    /// Write unconditionally. Never used for the pointer.
    case none
    /// Write only when the current object has exactly this etag (HTTP `If-Match`).
    case ifMatch(String)
    /// Write only when no object exists at the key (HTTP `If-None-Match: *`).
    case ifNoneMatch
}

/// The storage boundary. A vault needs three operations from a provider: get
/// with an entity tag, conditional put, and list by prefix. S3 compatible
/// stores provide them.
protocol VaultObjectStore {
    /// The object and its etag, or nil when the key does not exist.
    func get(_ key: String) async throws -> VaultStoredObject?

    /// Write an object and return its new etag. With a condition that does not
    /// hold, throws `VaultError.preconditionFailed` (HTTP 412, or 409 while a
    /// conflicting write is in flight) and changes nothing.
    @discardableResult
    func put(_ key: String, bytes: Data, condition: VaultPutCondition) async throws -> String

    /// Every key that starts with `prefix`, sorted.
    func list(prefix: String) async throws -> [String]
}

enum VaultEtag {
    /// The etag the local stores report: the first 32 hex characters of the content SHA-256, quoted.
    static func content(_ bytes: Data) -> String {
        "\"" + VaultHash.sha256Hex(bytes).prefix(32) + "\""
    }
}

/// In-memory store for tests and for staging. Counts writes so a test can assert that none happened.
actor InMemoryVaultObjectStore: VaultObjectStore {

    private var objects: [String: VaultStoredObject] = [:]
    /// Number of successful puts since creation.
    private(set) var writes = 0

    init() {}

    init(objects: [String: Data]) {
        self.objects = objects.mapValues { VaultStoredObject(bytes: $0, etag: VaultEtag.content($0)) }
    }

    func get(_ key: String) -> VaultStoredObject? {
        objects[key]
    }

    @discardableResult
    func put(_ key: String, bytes: Data, condition: VaultPutCondition) throws -> String {
        let current = objects[key]
        switch condition {
        case .none:
            break
        case .ifNoneMatch:
            if current != nil { throw VaultError.preconditionFailed(key: key, status: 412) }
        case .ifMatch(let etag):
            if current?.etag != etag { throw VaultError.preconditionFailed(key: key, status: 412) }
        }
        let etag = VaultEtag.content(bytes)
        objects[key] = VaultStoredObject(bytes: bytes, etag: etag)
        writes += 1
        return etag
    }

    func list(prefix: String) -> [String] {
        objects.keys.filter { $0.utf8.starts(with: prefix.utf8) }.sorted(by: VaultState.codeUnitLess)
    }

    /// Remove an object, for tests that model a missing or collected object.
    func remove(_ key: String) {
        objects[key] = nil
    }

    /// Copy every object, for example to fork a vault in a concurrency test.
    func clone() -> InMemoryVaultObjectStore {
        InMemoryVaultObjectStore(objects: objects.mapValues(\.bytes))
    }
}
