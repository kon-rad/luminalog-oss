import Foundation

// Client for the vault sync routes of the API (`/v1/vault/*`).
//
//   GET  /account    which backend the account is on, and the vault head
//   POST /revisions  commit one revision and its catalog delta
//   GET  /changes    catalog rows changed after a cursor
//   GET  /timeline   newest-first refs of entries or conversations, 20 a page
//   GET  /items      refs by ID
//
// Every refusal the routes document is a typed error. Callers branch on the
// case, never on message text. A client belongs to one account: a request is
// refused before it is sent, and its answer discarded, once that account is no
// longer the one signed in.

enum VaultSyncConstants {
    /// The vault format version this client writes. Sent as `X-Argo-Vault-Format`.
    static let clientFormatVersion = 1
    static let formatHeader = "X-Argo-Vault-Format"
    static let deviceHeader = "X-Argo-Device-Id"
    static let timelinePageSize = 20
    static let maxItemIds = 100
    static let maxDeltaRows = 500
    static let maxObjectsPerRequest = 100
    static let defaultChangesLimit = 200
}

/// Typed failures of the sync routes and of signed storage requests.
enum VaultCatalogError: Error, Equatable {
    /// 409: the catalog head is not the predecessor this commit named.
    case predecessorMismatch(headRevision: Int)
    /// 409: the account moved to another storage generation. Stop writing to this vault.
    case staleGeneration(storageGeneration: Int?)
    /// 423: a migration, provider switch or rollback holds writes. Keep the operation and retry later.
    case writesPaused
    /// 426: this client's vault format is older than the account accepts for writes.
    case clientUpdateRequired(minFormatVersion: Int?)
    /// 503 (or 502, 504): the API has no catalog configured or cannot reach it.
    case unavailable(status: Int)
    /// No response: offline or timed out.
    case network(String)
    /// The signed-in account is no longer the one this client was opened for, or it was closed.
    case accountChanged
    /// A 2xx answer that does not have the documented shape.
    case malformed(String)
    /// Any other refusal. `code` is the route's machine-readable code when it sent one.
    case http(status: Int, code: String)
    /// Storage answered a signed request with a status the store has no meaning for.
    case storage(key: String, op: String, status: Int)
    /// The storage holds a different vault than the account names.
    case vaultMismatch

    /// The typed error for one refusal body. The object URL route refuses writes with the same codes.
    static func refusal(status: Int, body: VaultJSON?) -> VaultCatalogError {
        let code = body?["error"]?.stringValue ?? body?["code"]?.stringValue ?? "http_\(status)"
        func count(_ name: String) -> Int? {
            guard let value = body?[name]?.safeInt, value >= 0 else { return nil }
            return value
        }
        if code == "predecessor_mismatch" { return .predecessorMismatch(headRevision: count("headRevision") ?? 0) }
        if code == "stale_generation" { return .staleGeneration(storageGeneration: count("storageGeneration")) }
        if code == "writes_paused" || status == 423 { return .writesPaused }
        if code == "client_update_required" || status == 426 {
            return .clientUpdateRequired(minFormatVersion: count("minFormatVersion"))
        }
        if code == "vault_unavailable" || status == 503 || status == 502 || status == 504 {
            return .unavailable(status: status)
        }
        return .http(status: status, code: code)
    }
}

struct VaultAccount: Equatable {
    /// `vault` or `firestore`.
    var backend: String
    var migrationState: String
    var storageGeneration: Int = 0
    var storageKind: String?
    var vaultId: String = ""
    var headRevision: Int = 0
    var headManifestSha256: String?
    var writesPaused = false
    var minFormatVersion = 1
    var root = ""
    /// True when the API says this account may move its journal to a vault. Absent on an older API: false.
    var migrationAllowed = false
    var supportsSave = false
    var supportsCallSave = false
    var fileMode = false
    var documentFormat: String?

    var isVault: Bool { backend == "vault" }
}

/// One catalog row of a revision. Types, dates and object keys only: never content.
struct VaultDeltaRow: Equatable {
    var itemId: String
    var itemType: String
    var parentId: String?
    var entryType: String?
    var createdAtMs: Int
    var updatedAtMs: Int
    var deleted: Bool
    var segmentKey: String
    var refs: [String] = []
    var flags = VaultJSONObject()

    var json: VaultJSON {
        var object = VaultJSONObject([("itemId", .string(itemId)), ("itemType", .string(itemType))])
        if let parentId { object["parentId"] = .string(parentId) }
        if let entryType { object["entryType"] = .string(entryType) }
        object["createdAtMs"] = .int(createdAtMs)
        object["updatedAtMs"] = .int(updatedAtMs)
        object["deleted"] = .bool(deleted)
        object["segmentKey"] = .string(segmentKey)
        object["refs"] = .array(refs.map { .string($0) })
        object["flags"] = .object(flags)
        return .object(object)
    }

    init(itemId: String, itemType: String, parentId: String? = nil, entryType: String? = nil, createdAtMs: Int,
         updatedAtMs: Int, deleted: Bool, segmentKey: String, refs: [String] = [], flags: VaultJSONObject = VaultJSONObject()) {
        self.itemId = itemId
        self.itemType = itemType
        self.parentId = parentId
        self.entryType = entryType
        self.createdAtMs = createdAtMs
        self.updatedAtMs = updatedAtMs
        self.deleted = deleted
        self.segmentKey = segmentKey
        self.refs = refs
        self.flags = flags
    }

    init?(json: VaultJSON?) {
        guard let itemId = json?["itemId"]?.stringValue, let itemType = json?["itemType"]?.stringValue,
              let segmentKey = json?["segmentKey"]?.stringValue else { return nil }
        self.init(
            itemId: itemId, itemType: itemType, parentId: json?["parentId"]?.stringValue,
            entryType: json?["entryType"]?.stringValue, createdAtMs: json?["createdAtMs"]?.safeInt ?? 0,
            updatedAtMs: json?["updatedAtMs"]?.safeInt ?? 0, deleted: json?["deleted"]?.boolValue ?? false,
            segmentKey: segmentKey, refs: (json?["refs"]?.arrayValue ?? []).compactMap(\.stringValue),
            flags: json?["flags"]?.objectValue ?? VaultJSONObject())
    }
}

struct VaultCommitRequest: Equatable {
    var operationId: String
    var storageGeneration: Int
    var expectedPredecessor: Int
    var revision: Int
    var manifestKey: String
    var manifestSha256: String
    var delta: [VaultDeltaRow]

    var json: VaultJSON {
        [
            "operationId": .string(operationId), "storageGeneration": .int(storageGeneration),
            "expectedPredecessor": .int(expectedPredecessor), "revision": .int(revision),
            "manifestKey": .string(manifestKey), "manifestSha256": .string(manifestSha256),
            "delta": .array(delta.map(\.json)),
        ]
    }
}

struct VaultCommitResponse: Equatable {
    var committed: Bool
    var revision: Int
    var cursor: Int
    var replayed: Bool
}

/// What the catalog knows about one live item.
struct VaultItemRef: Equatable {
    var itemId: String
    var itemType: String
    var parentId: String?
    var entryType: String?
    var createdAtMs: Int
    var updatedAtMs: Int
    var revision: Int
    var segmentKey: String
    var refs: [String] = []
    var thumbnailRef: String?
}

struct VaultTimelinePage: Equatable {
    var refs: [VaultItemRef]
    /// `<createdAtMs>.<itemId>` of the last ref when another page exists, else nil.
    var next: String?
    var headRevision: Int
}

struct VaultChangeItem: Equatable {
    var itemId: String
    var itemType: String
    var parentId: String?
    var revision: Int
    var deleted: Bool
    var createdAtMs: Int
    var updatedAtMs: Int
    var segmentKey: String
}

struct VaultChangesPage: Equatable {
    var items: [VaultChangeItem]
    var cursor: Int
    var headRevision: Int
    var hasMore: Bool
}

enum VaultTimelineType: String {
    case entry
    case conversation
}

/// The five operations the sync engine and the repositories need.
protocol CatalogClient: AnyObject, Sendable {
    func getAccount() async throws -> VaultAccount
    func commitRevision(_ request: VaultCommitRequest) async throws -> VaultCommitResponse
    func changes(after cursor: Int, limit: Int) async throws -> VaultChangesPage
    func timeline(type: VaultTimelineType, before: String?, limit: Int) async throws -> VaultTimelinePage
    func items(ids: [String]) async throws -> [VaultItemRef]
}

private actor VaultThrottle {
    private var until = ContinuousClock.now
    func wait() async throws {
        while until > .now { try await Task.sleep(until: until, clock: .continuous) }
    }

    func pause(attempt: Int, header: String?) -> Double {
        let backoff = Double(1 << attempt) + Double.random(in: 0...0.25)
        let seconds = max(backoff, min(header.flatMap(Double.init) ?? 0, 3600))
        until = max(until, .now.advanced(by: .seconds(seconds)))
        return seconds
    }
}

// MARK: - Account binding

/// Ties a client or store to one account. Once the signed-in account differs,
/// or `close()` was called (sign-out), nothing more is sent and answers in
/// flight are discarded.
final class VaultAccountGate: @unchecked Sendable {
    let account: String
    private let throttle = VaultThrottle()
    private let current: @Sendable () -> String?
    private let lock = NSLock()
    private var closed = false

    init(account: String, currentAccount: @escaping @Sendable () -> String?) {
        self.account = account
        self.current = currentAccount
    }

    /// Only repeat safe reads, URL signing and idempotent revision commits.
    func send(_ request: URLRequest, via transport: VaultHTTPTransport) async throws -> (Data, HTTPURLResponse) {
        let retryable = request.httpMethod == "GET" || ["object-urls", "revisions", "save"].contains(request.url?.lastPathComponent ?? "")
        for attempt in 0...2 {
            try await throttle.wait()
            try Task.checkCancellation()
            try check()
            let result = try await transport.send(request)
            try check()
            let status = result.1.statusCode
            // The edge returns HTML on rate limits. A structured 503 is a
            // catalog refusal and must reach the sync engine immediately.
            guard status == 429 || (status == 503 && (try? VaultJSON.parse(result.0))?.objectValue == nil) else { return result }
            let delay = await throttle.pause(attempt: attempt, header: result.1.value(forHTTPHeaderField: "Retry-After"))
            if !retryable || attempt == 2 || delay > 30 { return result }
        }
        throw URLError(.cannotConnectToHost)
    }

    var isActive: Bool {
        lock.lock()
        let isClosed = closed
        lock.unlock()
        return !isClosed && current() == account
    }

    /// Stop for good. Called on sign-out and when a different account signs in.
    func close() {
        lock.lock()
        closed = true
        lock.unlock()
    }

    func check() throws {
        if !isActive {
            close()
            throw VaultCatalogError.accountChanged
        }
    }
}

/// One HTTP exchange. The default sends through `URLSession`; tests substitute a recorder.
protocol VaultHTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

struct URLSessionVaultTransport: VaultHTTPTransport {
    let session: URLSession

    /// No HTTP cache and no cookies: the pointer changes under the same URL.
    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }

    init(session: URLSession = URLSessionVaultTransport.makeSession()) {
        self.session = session
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }
}

// MARK: - URLSession implementation

final class URLSessionCatalogClient: CatalogClient, @unchecked Sendable {

    private let baseURL: URL
    private let gate: VaultAccountGate
    private let token: @Sendable (_ forceRefresh: Bool) async throws -> String
    private let deviceId: String
    private let metadataOnly: Bool
    private let transport: VaultHTTPTransport

    /// `baseURL` is the vault route root, for example `https://<api host>/v1/vault`.
    init(baseURL: URL, gate: VaultAccountGate, deviceId: String,
         token: @escaping @Sendable (_ forceRefresh: Bool) async throws -> String,
         metadataOnly: Bool = false, transport: VaultHTTPTransport = URLSessionVaultTransport()) {
        self.metadataOnly = metadataOnly
        self.baseURL = baseURL
        self.gate = gate
        self.deviceId = deviceId
        self.token = token
        self.transport = transport
    }

    func getAccount() async throws -> VaultAccount {
        try Self.parseAccount(try await request("GET", "account"))
    }

    func saveFiles(_ body: VaultJSON) async throws {
        let reply = try await request("POST", "files", body: body, device: true)
        guard reply["committed"]?.boolValue == true else { throw VaultCatalogError.malformed("files") }
    }

    func save(_ commit: VaultCommitRequest, objects: [(String, Data)], pointer: Data, ifMatch: String?) async throws -> String {
        var body = commit.json.objectValue ?? [:]
        body["objects"] = .array(objects.map { ["key": .string($0.0), "data": .string($0.1.base64EncodedString())] })
        body["pointer"] = .string(pointer.base64EncodedString())
        body["ifMatch"] = ifMatch.map(VaultJSON.string) ?? .null
        let reply = try await request("POST", "save", body: .object(body), device: true)
        guard reply["committed"]?.boolValue == true, reply["revision"]?.safeInt == commit.revision,
              let etag = reply["pointerEtag"]?.stringValue, !etag.isEmpty else { throw VaultCatalogError.malformed("save") }
        return etag
    }

    func commitRevision(_ commit: VaultCommitRequest) async throws -> VaultCommitResponse {
        if commit.delta.count > VaultSyncConstants.maxDeltaRows {
            throw VaultCatalogError.http(status: 400, code: "invalid_request")
        }
        let body = try await request("POST", "revisions", body: commit.json, device: true)
        guard let revision = body["revision"]?.safeInt, let cursor = body["cursor"]?.safeInt else {
            throw VaultCatalogError.malformed("commit")
        }
        return VaultCommitResponse(
            committed: body["committed"]?.boolValue ?? false, revision: revision, cursor: cursor,
            replayed: body["replayed"]?.boolValue ?? false)
    }

    func changes(after cursor: Int, limit: Int) async throws -> VaultChangesPage {
        let body = try await request("GET", "changes", query: [("after", String(cursor)), ("limit", String(limit))])
        guard let items = body["items"]?.arrayValue, let newCursor = body["cursor"]?.safeInt,
              let head = body["headRevision"]?.safeInt else { throw VaultCatalogError.malformed("changes") }
        return VaultChangesPage(
            items: try items.map { item in
                guard let itemId = item["itemId"]?.stringValue, let itemType = item["itemType"]?.stringValue,
                      let revision = item["revision"]?.safeInt, let segmentKey = item["segmentKey"]?.stringValue else {
                    throw VaultCatalogError.malformed("change")
                }
                return VaultChangeItem(
                    itemId: itemId, itemType: itemType, parentId: item["parentId"]?.stringValue, revision: revision,
                    deleted: item["deleted"]?.boolValue ?? false, createdAtMs: item["createdAtMs"]?.safeInt ?? 0,
                    updatedAtMs: item["updatedAtMs"]?.safeInt ?? 0, segmentKey: segmentKey)
            },
            cursor: newCursor, headRevision: head, hasMore: body["hasMore"]?.boolValue ?? false)
    }

    func timeline(type: VaultTimelineType, before: String?, limit: Int) async throws -> VaultTimelinePage {
        var query = [("type", type.rawValue), ("limit", String(min(max(limit, 1), VaultSyncConstants.timelinePageSize)))]
        if type == .conversation { query.append(("order", "activity")) }
        if let before { query.append(("before", before)) }
        let body = try await request("GET", "timeline", query: query)
        guard let refs = body["refs"]?.arrayValue, let head = body["headRevision"]?.safeInt else {
            throw VaultCatalogError.malformed("timeline")
        }
        return VaultTimelinePage(refs: try refs.map(Self.parseRef), next: body["next"]?.stringValue, headRevision: head)
    }

    func items(ids: [String]) async throws -> [VaultItemRef] {
        var seen = Set<String>()
        let unique = ids.filter { !$0.isEmpty && seen.insert($0).inserted }
        var out: [VaultItemRef] = []
        var index = 0
        while index < unique.count {
            let batch = unique[index..<min(index + VaultSyncConstants.maxItemIds, unique.count)]
            index += VaultSyncConstants.maxItemIds
            let body = try await request("GET", "items", query: [("ids", batch.joined(separator: ","))])
            guard let refs = body["refs"]?.arrayValue else { throw VaultCatalogError.malformed("items") }
            out += try refs.map(Self.parseRef)
        }
        return out
    }

    // MARK: Parsing

    static func parseAccount(_ value: VaultJSON) throws -> VaultAccount {
        guard let backend = value["backend"]?.stringValue else { throw VaultCatalogError.malformed("account") }
        if backend == "firestore" {
            var account = VaultAccount(backend: backend, migrationState: value["migrationState"]?.stringValue ?? "none")
            account.migrationAllowed = value["migrationAllowed"]?.boolValue ?? false
            return account
        }
        guard backend == "vault", let generation = value["storageGeneration"]?.safeInt,
              let vaultId = value["vaultId"]?.stringValue, !vaultId.isEmpty,
              let head = value["headRevision"]?.safeInt else { throw VaultCatalogError.malformed("account") }
        if let format = value["documentFormat"] {
            guard format.stringValue == "argo-md/1", value["fileMode"]?.boolValue != true else {
                throw VaultCatalogError.malformed("account.documentFormat")
            }
        }
        return VaultAccount(
            backend: backend, migrationState: value["migrationState"]?.stringValue ?? "switched",
            storageGeneration: generation, storageKind: value["storageKind"]?.stringValue, vaultId: vaultId,
            headRevision: head, headManifestSha256: value["headManifestSha256"]?.stringValue,
            writesPaused: value["writesPaused"]?.boolValue ?? false,
            minFormatVersion: value["minFormatVersion"]?.safeInt ?? 1, root: value["root"]?.stringValue ?? "",
            supportsSave: value["supportsSave"]?.boolValue ?? false,
            supportsCallSave: value["supportsCallSave"]?.boolValue ?? false,
            fileMode: value["fileMode"]?.boolValue ?? false, documentFormat: value["documentFormat"]?.stringValue)
    }

    static func parseRef(_ value: VaultJSON) throws -> VaultItemRef {
        guard let itemId = value["itemId"]?.stringValue, !itemId.isEmpty,
              let created = value["createdAtMs"]?.safeInt, let revision = value["revision"]?.safeInt,
              let segmentKey = value["segmentKey"]?.stringValue, !segmentKey.isEmpty else {
            throw VaultCatalogError.malformed("ref")
        }
        return VaultItemRef(
            itemId: itemId, itemType: value["itemType"]?.stringValue ?? "entry",
            parentId: value["parentId"]?.stringValue, entryType: value["entryType"]?.stringValue,
            createdAtMs: created, updatedAtMs: value["updatedAtMs"]?.safeInt ?? created, revision: revision,
            segmentKey: segmentKey, refs: (value["refs"]?.arrayValue ?? []).compactMap(\.stringValue),
            thumbnailRef: value["thumbnailRef"]?.stringValue)
    }

    // MARK: Transport

    private func send(_ method: String, _ url: URL, token: String, body: Data?, device: Bool, copyingMedia: Bool) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        if copyingMedia { request.timeoutInterval = 600 }
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if method == "POST" {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if method == "POST" || device {
            request.setValue(url.lastPathComponent == "files" ? "2" : metadataOnly ? "3" : String(VaultSyncConstants.clientFormatVersion), forHTTPHeaderField: VaultSyncConstants.formatHeader)
        }
        if device { request.setValue(deviceId, forHTTPHeaderField: VaultSyncConstants.deviceHeader) }
        request.httpBody = body
        do {
            return try await gate.send(request, via: transport)
        } catch {
            try gate.check()
            throw VaultCatalogError.network(error.localizedDescription)
        }
    }

    func markdownJob(key: Data? = nil) async throws -> VaultJSON {
        if let key {
            return try await request("POST", "markdown-job", body: ["dataKey": .string(key.base64EncodedString())])
        }
        return try await request("GET", "markdown-job")
    }

    func markdown(_ body: VaultJSON) async throws -> VaultJSON {
        // Retry only replayable preparation calls, never live conditional writes.
        let preparing = ["copyMedia", "stageDocument", "stageIndex"].contains(body["op"]?.stringValue ?? "")
        var retries = 0
        while true {
            try Task.checkCancellation()
            do {
                return try await request("POST", "markdown", body: body)
            } catch let error as VaultCatalogError {
                guard preparing, retries < 2 else { throw error }
                switch error {
                case .network, .unavailable: break
                default: throw error
                }
                retries += 1
                try await Task.sleep(for: .seconds(2 * retries))
            }
        }
    }

    private func request(_ method: String, _ path: String, query: [(String, String)] = [],
                         body: VaultJSON? = nil, device: Bool = false) async throws -> VaultJSON {
        try gate.check()
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        if !query.isEmpty {
            components?.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
            // URLComponents leaves "+" alone; an item ID never holds one, but be exact anyway.
            let encoded = components?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            components?.percentEncodedQuery = encoded
        }
        guard let url = components?.url else { throw VaultCatalogError.malformed("url") }
        let copyingMedia = path == "markdown" && body?["op"] == "copyMedia"
        let payload = body.map { Data($0.encodedString().utf8) }
        var bearer = try await token(false)
        try gate.check()
        var (data, response) = try await send(method, url, token: bearer, body: payload, device: device, copyingMedia: copyingMedia)
        if response.statusCode == 401 {
            try gate.check()
            bearer = try await token(true)
            try gate.check()
            (data, response) = try await send(method, url, token: bearer, body: payload, device: device, copyingMedia: copyingMedia)
        }
        // The answer belongs to the account that asked. Drop it if that changed.
        try gate.check()
        let parsed = try? VaultJSON.parse(data)
        guard (200..<300).contains(response.statusCode) else {
            throw VaultCatalogError.refusal(status: response.statusCode, body: parsed)
        }
        guard let parsed, parsed.objectValue != nil else { throw VaultCatalogError.malformed(path) }
        return parsed
    }
}

// MARK: - Migration run

/// The move of an account from Firestore to its vault. It runs on the server;
/// the app starts it and reads its progress.
struct VaultMigrationRun: Equatable {
    /// `idle`, `running`, `interrupted`, `done` or `failed`.
    var state: String
    var stage = "starting"
    /// Counts for the current stage.
    var done = 0
    var total = 0
    var error: String?
    var dryRun = false

    init(state: String, stage: String = "starting", done: Int = 0, total: Int = 0, error: String? = nil, dryRun: Bool = false) {
        self.state = state
        self.stage = stage
        self.done = done
        self.total = total
        self.error = error
        self.dryRun = dryRun
    }

    init(json: VaultJSON) throws {
        guard let state = json["state"]?.stringValue else { throw VaultCatalogError.malformed("migration run") }
        self.init(
            state: state, stage: json["stage"]?.stringValue ?? "starting", done: json["done"]?.safeInt ?? 0,
            total: json["total"]?.safeInt ?? 0, error: json["error"]?.stringValue, dryRun: json["dryRun"]?.boolValue ?? false)
    }
}

protocol VaultMigrationAPI: Sendable {
    func getAccount() async throws -> VaultAccount
    /// Start the run, or continue one the server interrupted. The key is sent
    /// for the run only; the server does not store it.
    func startMigrationRun(dataKey: Data) async throws -> VaultMigrationRun
    func migrationRun() async throws -> VaultMigrationRun
}

extension URLSessionCatalogClient: VaultMigrationAPI {
    func startMigrationRun(dataKey: Data) async throws -> VaultMigrationRun {
        let body: VaultJSON = ["dataKey": .string(dataKey.base64EncodedString()), "dryRun": false]
        return try VaultMigrationRun(json: try await request("POST", "migration/run", body: body, device: true))
    }

    func migrationRun() async throws -> VaultMigrationRun {
        try VaultMigrationRun(json: try await request("GET", "migration/run", device: true))
    }
}
