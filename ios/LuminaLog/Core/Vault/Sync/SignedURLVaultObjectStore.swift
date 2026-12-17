import Foundation

// A `VaultObjectStore` backed by signed URLs (Argo storage).
//
// Every object request is two steps: ask `POST /v1/vault/object-urls` for a
// signed URL (at most 100 objects per call), then send the request straight to
// storage with exactly the headers the API returned. The conditional header
// (`If-Match` or `If-None-Match`) and the Content-Type of a put are part of the
// signature, so a put that drops or changes one is rejected by storage.
//
// The store belongs to one account. After sign-out or an account change it
// sends nothing more and discards answers in flight.

struct VaultObjectURLRequest: Hashable {
    var key: String
    /// `get`, `head`, `put` or `delete`.
    var op: String
    var contentType: String?
    /// The quoted ETag, unchanged.
    var ifMatch: String?
    var ifNoneMatch: Bool = false

    var json: VaultJSON {
        var object = VaultJSONObject([("key", .string(key)), ("op", .string(op))])
        if let contentType { object["contentType"] = .string(contentType) }
        if let ifMatch { object["ifMatch"] = .string(ifMatch) }
        if ifNoneMatch { object["ifNoneMatch"] = "*" }
        return .object(object)
    }
}

struct VaultSignedObjectURL: Equatable {
    var method: String
    var url: URL
    /// The request must carry exactly these headers with exactly these values.
    var headers: [(name: String, value: String)]
    var expiresAtMs: Int

    static func == (lhs: VaultSignedObjectURL, rhs: VaultSignedObjectURL) -> Bool {
        lhs.method == rhs.method && lhs.url == rhs.url && lhs.expiresAtMs == rhs.expiresAtMs
            && lhs.headers.map(\.name) == rhs.headers.map(\.name) && lhs.headers.map(\.value) == rhs.headers.map(\.value)
    }
}

actor SignedURLVaultObjectStore: VaultObjectStore {

    /// A cached URL is not used when it has less than this long to live.
    static let urlExpiryMarginMs = 30_000

    private let endpoint: URL
    private let gate: VaultAccountGate
    private let token: @Sendable (_ forceRefresh: Bool) async throws -> String
    private let storageGeneration: @Sendable () -> Int?
    private let formatVersion: Int
    private let transport: VaultHTTPTransport
    private let now: @Sendable () -> Int
    private var cache: [VaultObjectURLRequest: VaultSignedObjectURL] = [:]

    /// `endpoint` is the object URL route, for example `https://<api host>/v1/vault/object-urls`.
    init(endpoint: URL, gate: VaultAccountGate,
         storageGeneration: @escaping @Sendable () -> Int?,
         token: @escaping @Sendable (_ forceRefresh: Bool) async throws -> String,
         formatVersion: Int = VaultSyncConstants.clientFormatVersion,
         transport: VaultHTTPTransport = URLSessionVaultTransport(),
         now: @escaping @Sendable () -> Int = { Int(Date().timeIntervalSince1970 * 1000) }) {
        self.formatVersion = formatVersion
        self.endpoint = endpoint
        self.gate = gate
        self.storageGeneration = storageGeneration
        self.token = token
        self.transport = transport
        self.now = now
    }

    /// The header and the pointer are JSON documents; everything else is opaque bytes.
    static func contentType(for key: String) -> String {
        key == VaultFormat.headerKey || key == VaultFormat.pointerKey ? "application/json" : "application/octet-stream"
    }

    /// Stop for good and forget every signed URL.
    func close() {
        gate.close()
        cache.removeAll()
    }

    // MARK: VaultObjectStore

    func get(_ key: String) async throws -> VaultStoredObject? {
        let (data, response) = try await send(VaultObjectURLRequest(key: key, op: "get"), body: nil)
        if response.statusCode == 404 { return nil }
        guard response.statusCode == 200 else {
            throw VaultCatalogError.storage(key: key, op: "get", status: response.statusCode)
        }
        return VaultStoredObject(bytes: data, etag: try etag(of: response, key: key, op: "get"))
    }

    /// Write an object. A refused condition throws `VaultError.preconditionFailed`
    /// (412, or 409 while a conflicting write is in flight), which `VaultStorage.commit`
    /// turns into its typed conflict result.
    @discardableResult
    func put(_ key: String, bytes: Data, condition: VaultPutCondition) async throws -> String {
        var request = VaultObjectURLRequest(key: key, op: "put", contentType: Self.contentType(for: key))
        switch condition {
        case .none: break
        case .ifMatch(let etag): request.ifMatch = etag
        case .ifNoneMatch: request.ifNoneMatch = true
        }
        let (_, response) = try await send(request, body: bytes)
        if response.statusCode == 412 || response.statusCode == 409 {
            throw VaultError.preconditionFailed(key: key, status: response.statusCode)
        }
        guard (200..<300).contains(response.statusCode) else {
            throw VaultCatalogError.storage(key: key, op: "put", status: response.statusCode)
        }
        return try etag(of: response, key: key, op: "put")
    }

    /// The object URL route has no list operation. Reading and committing a
    /// vault reach every object through a key named by an authenticated parent
    /// and never list.
    func list(prefix: String) async throws -> [String] {
        try gate.check()
        throw VaultError.storage("Listing \"\(prefix)\" is not available through signed URLs")
    }

    // MARK: Beyond VaultObjectStore

    /// Size and ETag without the body, or nil when the key does not exist.
    func head(_ key: String) async throws -> (etag: String, bytes: Int?)? {
        let (_, response) = try await send(VaultObjectURLRequest(key: key, op: "head"), body: nil)
        if response.statusCode == 404 { return nil }
        guard response.statusCode == 200 else {
            throw VaultCatalogError.storage(key: key, op: "head", status: response.statusCode)
        }
        let length = response.value(forHTTPHeaderField: "Content-Length").flatMap(Int.init)
        return (try etag(of: response, key: key, op: "head"), length)
    }

    /// Delete an object. The route refuses the header, the pointer, manifests and segments.
    func delete(_ key: String) async throws {
        let (_, response) = try await send(VaultObjectURLRequest(key: key, op: "delete"), body: nil)
        guard (200..<300).contains(response.statusCode) || response.statusCode == 404 else {
            throw VaultCatalogError.storage(key: key, op: "delete", status: response.statusCode)
        }
    }

    /// Sign URLs ahead of use, 100 per route call. URLs are kept until shortly before they expire.
    func prepare(_ requests: [VaultObjectURLRequest]) async throws {
        var seen = Set<VaultObjectURLRequest>()
        let wanted = requests.filter { seen.insert($0).inserted && cached($0) == nil }
        var index = 0
        while index < wanted.count {
            let batch = Array(wanted[index..<min(index + VaultSyncConstants.maxObjectsPerRequest, wanted.count)])
            index += VaultSyncConstants.maxObjectsPerRequest
            let signed = try await requestBatch(batch)
            for (request, url) in zip(batch, signed) { cache[request] = url }
        }
    }

    /// A signed URL for a transfer the caller performs itself: a background upload of a large file, or a download to disk.
    func signedURL(_ request: VaultObjectURLRequest) async throws -> VaultSignedObjectURL {
        if let ready = cached(request) { return ready }
        guard let signed = try await requestBatch([request]).first else { throw VaultCatalogError.malformed("object-urls") }
        cache[request] = signed
        return signed
    }

    /// Fetch several objects with their URLs signed in batches. Missing keys are nil.
    func getMany(_ keys: [String]) async throws -> [VaultStoredObject?] {
        try await prepare(keys.map { VaultObjectURLRequest(key: $0, op: "get") })
        var out: [VaultStoredObject?] = []
        for key in keys { out.append(try await get(key)) }
        return out
    }

    // MARK: Internals

    private func cached(_ request: VaultObjectURLRequest) -> VaultSignedObjectURL? {
        guard let found = cache[request], found.expiresAtMs - Self.urlExpiryMarginMs > now() else { return nil }
        return found
    }

    private func etag(of response: HTTPURLResponse, key: String, op: String) throws -> String {
        guard let etag = response.value(forHTTPHeaderField: "ETag"), !etag.isEmpty else {
            throw VaultCatalogError.storage(key: key, op: op, status: 0)
        }
        return etag
    }

    /// One signed request to storage. A 403 (expired or rejected URL) is retried once with a new URL.
    private func send(_ request: VaultObjectURLRequest, body: Data?) async throws -> (Data, HTTPURLResponse) {
        var attempt = 0
        while true {
            try gate.check()
            let signed: VaultSignedObjectURL
            if attempt == 0, let found = cached(request) {
                signed = found
            } else {
                signed = try await requestBatch([request])[0]
                if request.op == "get" || request.op == "head" { cache[request] = signed }
            }
            // A put URL carries a condition for one write. Never keep it after use.
            if request.op != "get" && request.op != "head" { cache[request] = nil }
            try gate.check()
            var urlRequest = URLRequest(url: signed.url)
            urlRequest.httpMethod = signed.method
            urlRequest.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            urlRequest.httpShouldHandleCookies = false
            // Exactly what the API returned, nothing added.
            for header in signed.headers { urlRequest.setValue(header.value, forHTTPHeaderField: header.name) }
            urlRequest.httpBody = body
            let result: (Data, HTTPURLResponse)
            do {
                result = try await transport.send(urlRequest)
            } catch {
                try gate.check()
                throw VaultCatalogError.network(error.localizedDescription)
            }
            // The answer belongs to the account that asked.
            try gate.check()
            if result.1.statusCode == 403 && attempt == 0 {
                cache[request] = nil
                attempt += 1
                continue
            }
            return result
        }
    }

    private func postURLs(_ requests: [VaultObjectURLRequest], token bearer: String) async throws -> (Data, HTTPURLResponse) {
        try gate.check()
        var body = VaultJSONObject()
        if let generation = storageGeneration() { body["storageGeneration"] = .int(generation) }
        body["objects"] = .array(requests.map(\.json))
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(String(formatVersion), forHTTPHeaderField: VaultSyncConstants.formatHeader)
        request.httpBody = Data(VaultJSON.object(body).encodedString().utf8)
        do {
            return try await gate.send(request, via: transport)
        } catch {
            try gate.check()
            throw VaultCatalogError.network(error.localizedDescription)
        }
    }

    /// One call to the object URL route for at most 100 objects.
    private func requestBatch(_ requests: [VaultObjectURLRequest]) async throws -> [VaultSignedObjectURL] {
        precondition(requests.count <= VaultSyncConstants.maxObjectsPerRequest)
        try gate.check()
        var bearer = try await token(false)
        var (data, response) = try await postURLs(requests, token: bearer)
        if response.statusCode == 401 {
            try gate.check()
            bearer = try await token(true)
            (data, response) = try await postURLs(requests, token: bearer)
        }
        try gate.check()
        let parsed = try? VaultJSON.parse(data)
        guard (200..<300).contains(response.statusCode) else {
            throw VaultCatalogError.refusal(status: response.statusCode, body: parsed)
        }
        guard let objects = parsed?["objects"]?.arrayValue, objects.count == requests.count else {
            throw VaultCatalogError.malformed("object-urls")
        }
        return try zip(requests, objects).map { asked, value in
            guard value["key"]?.stringValue == asked.key, value["op"]?.stringValue == asked.op,
                  let method = value["method"]?.stringValue, ["GET", "HEAD", "PUT", "DELETE"].contains(method),
                  let text = value["url"]?.stringValue, let url = URL(string: text),
                  let expires = value["expiresAtMs"]?.safeInt, let headers = value["headers"]?.objectValue else {
                throw VaultCatalogError.malformed("object-urls entry for \(asked.key)")
            }
            var sent: [(name: String, value: String)] = []
            for pair in headers.pairs {
                guard let headerValue = pair.value.stringValue else {
                    throw VaultCatalogError.malformed("object-urls headers for \(asked.key)")
                }
                sent.append((pair.key, headerValue))
            }
            return VaultSignedObjectURL(method: method, url: url, headers: sent, expiresAtMs: expires)
        }
    }
}
