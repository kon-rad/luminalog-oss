import CryptoKit
import Foundation

/// The body stays separate from extensible header fields. Conversation clients
/// supply their framed transcript, never individual message files.
struct MarkdownFile {
    var header: VaultJSONObject
    var body: String

    static let invalid = VaultError.format("Invalid Markdown document")
    var deleted: Bool { header["format"] == "argo-md/deleted/1" }
    var assets: [VaultJSON] { header["assets"]?.arrayValue ?? [] }

    func content() throws -> String {
        guard let value = header["meta"]?["generatedSuffix"] else { return body }
        guard let suffix = value.stringValue, body.utf8.suffix(suffix.utf8.count).elementsEqual(suffix.utf8) else {
            throw VaultError.integrity("Review changed Markdown links")
        }
        return String(decoding: body.utf8.dropLast(suffix.utf8.count), as: UTF8.self)
    }

    func address() throws -> String {
        guard let id = header["id"]?.stringValue,
              id.range(of: #"\A[A-Za-z0-9_-]{1,128}\z"#, options: .regularExpression) != nil,
              let kind = header["kind"]?.stringValue, ["entry", "conversation"].contains(kind) else {
            throw Self.invalid
        }
        let folder = kind == "entry" ? "entries" : "conversations"
        return VaultHash.sha256Hex(Data("\(folder)/\(id).md".utf8))
    }

    func encoded() throws -> String {
        _ = try address()
        let json = VaultJSON.object(header).encodedString()
        if deleted {
            guard body.isEmpty, header.count == 3 else { throw Self.invalid }
            return json
        }
        guard header["format"] == "argo-md/1", header["title"]?.stringValue != nil,
              header["body"] == nil, header["messages"] == nil,
              header["meta"] == nil || header["meta"]?.objectValue != nil,
              let created = header["createdAtMs"]?.safeInt, created >= 0,
              let updated = header["updatedAtMs"]?.safeInt, updated >= created,
              header["assets"]?.arrayValue != nil, assets.count <= 128 else { throw Self.invalid }
        if header["kind"] == "conversation" { _ = try MarkdownTurn.read(body) }
        for asset in assets {
            guard VaultHash.isHex64(asset["digest"]), let size = asset["bytes"]?.safeInt, size >= 0,
                  let name = asset["name"]?.stringValue, !["", ".", ".."].contains(name),
                  name.range(of: #"[\\/\x00-\x1f]"#, options: .regularExpression) == nil,
                  let mime = asset["mime"]?.stringValue,
                  mime.range(of: #"\A[A-Za-z0-9_.+-]+/[A-Za-z0-9_.+-]+\z"#, options: .regularExpression) != nil
            else { throw Self.invalid }
        }
        return "---\n" + json + "\n---\n" + body
    }

    static func decode(_ text: String) throws -> Self {
        let data = Data(text.utf8)
        let file: Self
        if data.starts(with: "---\n".utf8) {
            let rest = data.dropFirst(4)
            guard let end = rest.firstIndex(of: 10), rest[end...].starts(with: "\n---\n".utf8),
                  let header = try VaultJSON.parse(Data(rest[..<end])).objectValue,
                  header["format"] == "argo-md/1" else { throw invalid }
            file = Self(header: header, body: String(decoding: rest[(end + 5)...], as: UTF8.self))
        } else {
            guard let header = try VaultJSON.parse(data).objectValue,
                  header["format"] == "argo-md/deleted/1" else { throw invalid }
            file = Self(header: header, body: "")
        }
        _ = try file.encoded()
        return file
    }
}

@MainActor
final class MarkdownRepository {
    struct Head {
        let file: MarkdownFile
        let revision: Int
        let etag: String
    }

    struct Conflict: LocalizedError {
        let operation: UUID
        let draft: Head
        let current: Head?
        var errorDescription: String? { "This document changed elsewhere. Your draft was retained for review." }
    }

    private let documents = "vault/markdown/v1/documents/"
    private let assets = "vault/markdown/v1/assets/"
    let directory: URL
    private let vault: String
    private let generation: Int
    private let unlocked: () throws -> VaultKey
    private let post: (VaultJSON) async throws -> VaultJSON
    private let invalid = MarkdownFile.invalid

    init(owner: String, vault: String, generation: Int, directory: URL,
         unlocked: @escaping () throws -> VaultKey,
         post: @escaping (VaultJSON) async throws -> VaultJSON) throws {
        guard !owner.isEmpty, UUID(uuidString: vault) != nil, generation > 0 else { throw MarkdownFile.invalid }
        let scope: VaultJSON = [.string(owner), .string(vault), .int(generation)]
        self.directory = directory.appendingPathComponent("md-" + VaultHash.sha256Hex(Data(scope.encodedString().utf8)))
        self.vault = vault
        self.generation = generation
        self.unlocked = unlocked
        self.post = post
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
    }

    func key() throws -> VaultKey { try unlocked() }

    private func request(_ fields: VaultJSONObject) async throws -> VaultJSON {
        _ = try unlocked()
        var body = fields
        body["format"] = "argo-md/1"
        body["vaultId"] = .string(vault)
        body["storageGeneration"] = .int(generation)
        let reply = try await post(.object(body))
        _ = try unlocked()
        return reply
    }

    private func open(_ wire: VaultJSON, path: String) throws -> Head {
        guard path.hasPrefix(documents), let etag = wire["etag"]?.stringValue, !etag.isEmpty,
              let bytes = VaultEnvelope.decodeBase64(wire["bytes"]) else { throw invalid }
        let head = try VaultJSON.parse(bytes)
        guard let revision = head["revision"]?.safeInt, revision > 0,
              let envelope = VaultEnvelope.field(head["envelope"]) else { throw invalid }
        let address = String(path.dropFirst(documents.count))
        let text = try unlocked().openEnvelope(envelope, aad: "argo-md/1|\(vault)|\(address)|\(revision)")
        let file = try MarkdownFile.decode(text)
        guard try file.address() == address else { throw invalid }
        return Head(file: file, revision: revision, etag: etag)
    }

    private var cache: URL { directory.appendingPathComponent("heads") }

    func reopen() throws -> [String: Head] {
        guard FileManager.default.fileExists(atPath: cache.path) else { return [:] }
        guard let rows = try VaultJSON.parse(Data(contentsOf: cache)).objectValue else { throw invalid }
        var result: [String: Head] = [:]
        for (path, wire) in rows.pairs { result[path] = try open(wire, path: path) }
        return result
    }

    func refresh() async throws -> [String: Head] {
        let listing = try await request(["op": "list"])
        guard let keys = listing["keys"]?.arrayValue else { throw invalid }
        let inventory = listing["available"]?.arrayValue.map { Set($0.compactMap { $0.stringValue }) }
        let prior = try? VaultJSON.parse(Data(contentsOf: cache))
        var rows = VaultJSONObject()
        var heads: [String: Head] = [:]
        for item in keys {
            guard let path = item.stringValue, path.hasPrefix(documents), rows[path] == nil,
                  VaultHash.isLowerHex(String(path.dropFirst(documents.count)), count: 64) else { throw invalid }
            let wire: VaultJSON
            if let cached = prior?[path], let tag = listing["etags"]?[path]?.stringValue,
               cached["etag"]?.stringValue == tag { wire = cached }
            else { wire = try await request(["op": "get", "key": item]) }
            let head = try open(wire, path: path)
            for asset in head.file.assets {
                if let inventory {
                    guard let digest = asset["digest"]?.stringValue, inventory.contains(digest) else { throw invalid }
                } else { _ = try await download(asset) }
            }
            rows[path] = wire
            heads[path] = head
        }
        for (path, old) in try reopen() {
            guard let next = heads[path], next.revision >= old.revision,
                  next.revision != old.revision || next.etag == old.etag,
                  !old.file.deleted || next.revision == old.revision else {
                throw VaultError.integrity("Missing or regressing Markdown head")
            }
        }
        try Data(VaultJSON.object(rows).encodedString().utf8).write(to: cache, options: .atomic)
        return heads
    }

    func attachment(_ data: Data, name: String, mime: String) throws -> (asset: VaultJSON, upload: VaultJSON) {
        let bytes = try VaultMedia.encrypt(data, key: unlocked())
        guard bytes.count <= 7 * 1024 * 1024 else { throw invalid }
        let digest = VaultHash.sha256Hex(bytes)
        return (["digest": .string(digest), "name": .string(name), "mime": .string(mime), "bytes": .int(data.count)],
                ["op": "put", "key": .string(assets + digest), "ifNoneMatch": "*", "bytes": .string(bytes.base64EncodedString())])
    }

    // The uploader precedes journal save. Persist its encrypted bytes and
    // sealed display metadata until the mutation owns a complete copy.
    func prepareMedia(_ data: Data, name: String, mime: String) throws -> String {
        let pair = try attachment(data, name: name, mime: mime)
        guard let digest = pair.asset["digest"]?.stringValue else { throw invalid }
        let descriptor = try unlocked().seal(pair.asset.encodedString(), aad: mediaContext(digest))
        let row: VaultJSON = ["descriptor": descriptor.json, "upload": pair.upload]
        try Data(row.encodedString().utf8).write(to: directory.appendingPathComponent("asset-" + digest), options: .atomic)
        return "assets/" + digest
    }

    private func mediaContext(_ digest: String) -> String {
        "argo-md/1|\(vault)|\(generation)|asset|\(digest)"
    }

    func prepared(_ ref: String) throws -> (asset: VaultJSON, upload: VaultJSON) {
        guard ref.hasPrefix("assets/") else { throw invalid }
        let digest = String(ref.dropFirst("assets/".count))
        guard VaultHash.isLowerHex(digest, count: 64) else { throw invalid }
        let row = try VaultJSON.parse(Data(contentsOf: directory.appendingPathComponent("asset-" + digest)))
        guard let descriptor = VaultSealedField(json: row["descriptor"]), descriptor.aad == mediaContext(digest),
              let upload = row["upload"], upload["key"] == .string(assets + digest) else { throw invalid }
        let asset = try VaultJSON.parse(unlocked().open(descriptor))
        guard asset["digest"] == .string(digest) else { throw invalid }
        return (asset, upload)
    }

    func prepareFile(_ source: URL, name: String, mime: String) async throws -> String {
        guard let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize else { throw invalid }
        if size < 6 * 1024 * 1024 { return try prepareMedia(Data(contentsOf: source), name: name, mime: mime) }
        let temp = directory.appendingPathComponent("encrypt-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let digest = try await Self.encrypt(source, to: temp, key: unlocked())
        let length = try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard let length, length <= 1024 * 1024 * 1024 else { throw invalid }
        let asset: VaultJSON = ["digest": .string(digest), "name": .string(name), "mime": .string(mime), "bytes": .int(size)]
        let descriptor = try unlocked().seal(asset.encodedString(), aad: mediaContext(digest))
        let row: VaultJSON = ["descriptor": descriptor.json, "upload": ["key": .string(assets + digest), "length": .int(length)]]
        try FileManager.default.moveItem(at: temp, to: directory.appendingPathComponent("binary-" + digest))
        try Data(row.encodedString().utf8).write(to: directory.appendingPathComponent("asset-" + digest), options: .atomic)
        return "assets/" + digest
    }

    nonisolated private static func encrypt(_ source: URL, to temp: URL, key: VaultKey) async throws -> String {
        try MediaCipher(key: key.symmetricKey).encryptFile(at: source, to: temp)
        return try MarkdownMediaIO.hash(temp)
    }

    private func signed(_ params: VaultJSONObject) async throws -> URL {
        guard let raw = try await request(params)["url"]?.stringValue, let url = URL(string: raw),
              url.scheme == "https" else { throw invalid }
        return url
    }

    func downloadFile(_ asset: VaultJSON, to destination: URL) async throws {
        guard let digest = asset["digest"]?.stringValue, VaultHash.isHex64(asset["digest"]),
              let size = asset["bytes"]?.safeInt, !FileManager.default.fileExists(atPath: destination.path) else { throw invalid }
        if size < 6 * 1024 * 1024 {
            try await download(asset).write(to: destination, options: .completeFileProtection)
            return
        }
        let url = try await signed(["op": "assetRead", "digest": .string(digest)])
        let downloads = URLSession(configuration: .ephemeral)
        defer { downloads.invalidateAndCancel() }
        let (file, response) = try await MarkdownMediaIO.fetch(url, downloads: downloads)
        defer { try? FileManager.default.removeItem(at: file) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw invalid }
        do {
            try await Self.decrypt(file, to: destination, digest: digest, key: unlocked())
            _ = try unlocked()
            guard try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize == size else { throw invalid }
        } catch { try? FileManager.default.removeItem(at: destination); throw error }
    }

    nonisolated private static func decrypt(_ file: URL, to dest: URL, digest: String, key: VaultKey) async throws {
        guard try MarkdownMediaIO.hash(file) == digest else { throw MarkdownFile.invalid }
        try MediaCipher(key: key.symmetricKey).decryptFile(at: file, to: dest)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: dest.path)
    }

    func mediaAsset(_ ref: String) throws -> VaultJSON {
        for head in try reopen().values where !head.file.deleted {
            let digest = head.file.header["meta"]?["media"]?[ref]?.stringValue
            if let asset = head.file.assets.first(where: {
                guard let hash = $0["digest"]?.stringValue else { return false }
                return hash == digest || "assets/" + hash == ref
            }) { return asset }
        }
        throw invalid
    }

    func media(_ ref: String) async throws -> Data { try await download(mediaAsset(ref)) }

    func download(_ asset: VaultJSON) async throws -> Data {
        if (asset["bytes"]?.safeInt ?? 0) >= 6 * 1024 * 1024 {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: tmp) }
            try await downloadFile(asset, to: tmp)
            return try Data(contentsOf: tmp, options: .mappedIfSafe)
        }
        guard let digest = asset["digest"]?.stringValue, VaultHash.isHex64(asset["digest"]) else { throw invalid }
        let wire = try await request(["op": "get", "key": .string(assets + digest)])
        guard let bytes = VaultEnvelope.decodeBase64(wire["bytes"]), VaultHash.sha256Hex(bytes) == digest else {
            throw VaultError.integrity("Missing or corrupt Markdown attachment")
        }
        let data = try VaultMedia.decrypt(bytes, key: unlocked())
        guard data.count == asset["bytes"]?.safeInt else { throw invalid }
        return data
    }

    func stage(_ file: MarkdownFile?, base: Head? = nil, uploads: [VaultJSON] = []) throws -> UUID {
        guard let ref = file ?? base?.file, file?.deleted != true else { throw invalid }
        let address = try ref.address()
        let path = documents + address
        var put: VaultJSONObject = ["op": "put", "key": .string(path), "deleted": .bool(file == nil)]
        if let base {
            guard let known = try reopen()[path], !known.file.deleted, known.etag == base.etag,
                  known.revision == base.revision, try base.file.address() == address else { throw invalid }
            if let file {
                guard file.header["createdAtMs"] == known.file.header["createdAtMs"],
                      let updated = file.header["updatedAtMs"]?.safeInt,
                      let previous = known.file.header["updatedAtMs"]?.safeInt, updated >= previous else { throw invalid }
            }
            put["baseRevision"] = .int(base.revision)
            put["ifMatch"] = .string(base.etag)
        } else { put["ifNoneMatch"] = "*" }
        let next = file ?? MarkdownFile(header: ["format": "argo-md/deleted/1", "kind": ref.header["kind"]!,
                                                  "id": ref.header["id"]!], body: "")
        let revision = (base?.revision ?? 0) + 1
        guard revision <= 9007199254740991 else { throw invalid }
        let envelope = try unlocked().sealEnvelope(next.encoded(), aad: "argo-md/1|\(vault)|\(address)|\(revision)")
        let wire: VaultJSON = ["revision": .int(revision), "envelope": VaultEnvelope.json(envelope)]
        let bytes = Data(wire.encodedString().utf8)
        guard bytes.count <= 7 * 1024 * 1024 else { throw invalid }
        put["bytes"] = .string(bytes.base64EncodedString())
        put["assets"] = .array(next.assets.compactMap { $0["digest"] })
        let row: VaultJSON = ["uploads": .array(uploads), "head": .object(put)]
        let id = UUID()
        try Data(row.encodedString().utf8).write(to: directory.appendingPathComponent(id.uuidString), options: .atomic)
        return id
    }

    func pending() throws -> [UUID] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).compactMap(UUID.init(uuidString:))
    }

    func draft(_ id: UUID) throws -> Head {
        let row = try VaultJSON.parse(Data(contentsOf: directory.appendingPathComponent(id.uuidString)))
        guard var put = row["head"]?.objectValue, let path = put["key"]?.stringValue else { throw invalid }
        put["etag"] = "pending"
        return try open(.object(put), path: path)
    }

    // Polls and foreground saves can overlap. All repository instances for
    // this process share a single flight per owner-scoped queue file.
    private static var flights: [URL: Task<Head, Error>] = [:]

    func resume() async throws -> [Conflict] {
        var conflicts: [Conflict] = []
        for id in try pending() {
            guard FileManager.default.fileExists(atPath: directory.appendingPathComponent(id.uuidString).path) else { continue }
            do { _ = try await retry(id) }
            catch let conflict as Conflict { conflicts.append(conflict) }
        }
        return conflicts
    }

    func resolve(_ conflict: Conflict, replacement: MarkdownFile?) async throws -> Head {
        guard let base = conflict.current, !base.file.deleted,
              try base.file.address() == conflict.draft.file.address() else { throw invalid }
        let url = directory.appendingPathComponent(conflict.operation.uuidString)
        let row = try VaultJSON.parse(Data(contentsOf: url))
        guard row["conflict"] == true else { throw invalid }
        let uploads = (row["uploads"]?.arrayValue ?? []).filter { upload in
            replacement?.assets.contains { asset in
                upload["key"]?.stringValue == assets + (asset["digest"]?.stringValue ?? "")
            } == true
        }
        let saved = try await retry(stage(replacement, base: base, uploads: uploads))
        try FileManager.default.removeItem(at: url)
        return saved
    }

    func retry(_ id: UUID) async throws -> Head {
        let path = directory.appendingPathComponent(id.uuidString)
        if let task = Self.flights[path] { return try await task.value }
        let task = Task { try await self.publish(id) }
        Self.flights[path] = task
        defer { Self.flights[path] = nil }
        return try await task.value
    }

    private func publish(_ id: UUID) async throws -> Head {
        let url = directory.appendingPathComponent(id.uuidString)
        let row = try VaultJSON.parse(Data(contentsOf: url))
        let candidate = try draft(id)
        guard let put = row["head"]?.objectValue, let path = put["key"]?.stringValue,
              let uploads = row["uploads"]?.arrayValue else { throw invalid }
        if row["conflict"] == true {
            throw Conflict(operation: id, draft: candidate, current: try reopen()[path])
        }
        func retainConflict() throws {
            guard var fields = row.objectValue else { throw invalid }
            fields["conflict"] = true
            try Data(VaultJSON.object(fields).encodedString().utf8).write(to: url, options: .atomic)
        }
        for upload in uploads {
            guard let fields = upload.objectValue, let key = fields["key"]?.stringValue,
                  key.hasPrefix(assets),
                  candidate.file.assets.contains(where: { assets + ($0["digest"]?.stringValue ?? "") == key })
            else { throw invalid }
            if let length = fields["length"]?.safeInt {
                let digest = String(key.dropFirst(assets.count))
                guard VaultHash.isLowerHex(digest, count: 64) else { throw invalid }
                let file = directory.appendingPathComponent("binary-" + digest)
                let url = try await signed(["op": "assetWrite", "digest": .string(digest), "length": .int(length)])
                var req = URLRequest(url: url)
                req.httpMethod = "PUT"
                req.setValue("*", forHTTPHeaderField: "If-None-Match")
                req.setValue(String(length), forHTTPHeaderField: "Content-Length")
                req.timeoutInterval = 900
                let (_, response) = try await URLSession.shared.upload(for: req, fromFile: file)
                guard let code = (response as? HTTPURLResponse)?.statusCode, code == 200 || code == 412 else { throw invalid }
            } else {
                guard let bytes = VaultEnvelope.decodeBase64(fields["bytes"]), key == assets + VaultHash.sha256Hex(bytes) else { throw invalid }
                _ = try await request(fields)
            }
        }
        for asset in candidate.file.assets where (asset["bytes"]?.safeInt ?? 0) < 6 * 1024 * 1024 {
            _ = try await download(asset)
        }
        let result: VaultJSON
        do {
            result = try await request(put)
        } catch VaultError.preconditionFailed {
            try retainConflict()
            throw Conflict(operation: id, draft: candidate, current: try await refresh()[path])
        }
        guard let saved = try await refresh()[path], saved.revision == candidate.revision,
              saved.etag == result["etag"]?.stringValue,
              try VaultJSON.parse(Data(contentsOf: cache))[path]?["bytes"] == put["bytes"] else {
            try retainConflict()
            throw Conflict(operation: id, draft: candidate, current: try reopen()[path])
        }
        try FileManager.default.removeItem(at: url)
        for upload in uploads {
            if let path = upload["key"]?.stringValue {
                let digest = String(path.dropFirst(assets.count))
                try? FileManager.default.removeItem(at: directory.appendingPathComponent("asset-" + digest))
                try? FileManager.default.removeItem(at: directory.appendingPathComponent("binary-" + digest))
            }
        }
        return saved
    }
}

enum MarkdownMediaIO {
    static func hash(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var digest = SHA256()
        while let data = try file.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            digest.update(data: data)
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func fetch(_ url: URL, downloads: URLSession) async throws -> (URL, URLResponse) {
        for attempt in 0..<3 {
            try Task.checkCancellation()
            do {
                let pair = try await downloads.download(from: url)
                if let code = (pair.1 as? HTTPURLResponse)?.statusCode, code >= 500, attempt < 2 {
                    try? FileManager.default.removeItem(at: pair.0)
                } else { return pair }
            } catch let error as URLError where attempt < 2 && error.code != .cancelled {}
            try await Task.sleep(for: .seconds(attempt + 1))
        }
        throw MarkdownFile.invalid
    }
}
