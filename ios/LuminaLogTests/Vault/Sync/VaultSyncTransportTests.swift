import UIKit
import XCTest
@testable import LuminaLog

/// Records every request and answers from a script: the API routes and storage in one fake.
private final class RecordingTransport: VaultHTTPTransport, @unchecked Sendable {
    struct Answer {
        var status = 200
        var body = Data()
        var headers: [String: String] = [:]
    }

    private let lock = NSLock()
    private var recorded: [URLRequest] = []
    private let respond: @Sendable (URLRequest, Int) throws -> Answer

    init(_ respond: @escaping @Sendable (URLRequest, Int) throws -> Answer) {
        self.respond = respond
    }

    var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.lock()
        recorded.append(request)
        let index = recorded.count - 1
        lock.unlock()
        let answer = try respond(request, index)
        let response = HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers)!
        return (answer.body, response)
    }
}

final class VaultSyncTransportTests: XCTestCase {

    @MainActor
    func testMarkdownJobStatusAfterRelaunchNeedsNoKey() async throws {
        let recorder = RecordingTransport { _, _ in
            .init(body: Data(#"{"state":"running","stage":"media","done":6,"total":723}"#.utf8))
        }
        _ = try await client(recorder).markdownJob(key: Data(repeating: 1, count: 32))
        let status = try await client(recorder).markdownJob()
        XCTAssertEqual(recorder.requests.map { $0.httpMethod }, ["POST", "GET"])
        XCTAssertEqual(recorder.requests.first?.url?.lastPathComponent, "markdown-job")
        let warning = JournalArchive.copyStatus(status, pending: 2)
        XCTAssertTrue(warning.contains("Pending changes at submission: 2"))
        XCTAssertTrue(warning.contains("6 of 723"))
        XCTAssertFalse(JournalArchive.copyStatus(status).contains("Pending changes"))
        XCTAssertNil(recorder.requests.last?.httpBody)
        XCTAssertTrue(JournalArchive.copyStatus(status).contains("6 of 723"))
        XCTAssertTrue(JournalArchive.copyStatus(["state":"partial","missing":8]).contains("Missing 8"))
    }

    func testMediaPreparationRetriesTimeoutWithoutExtendingLiveWrites() async throws {
        let recorder = RecordingTransport { _, index in
            if index == 0 || index == 2 { throw URLError(.timedOut) }
            return .init(body: Data("{}".utf8))
        }
        let api = client(recorder)
        _ = try await api.markdown(["op": "copyMedia"])
        do {
            _ = try await api.markdown(["op": "put"])
            XCTFail("Live writes must not retry")
        } catch VaultCatalogError.network {}
        XCTAssertEqual(recorder.requests.map { $0.timeoutInterval }, [600, 600, 60])
        XCTAssertEqual(recorder.requests.first?.httpBody, recorder.requests.dropFirst().first?.httpBody)
    }

    @MainActor
    func testNativeVideoIsEncryptedOnDiskAndSurvivesReopening() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = UUID().uuidString
        let key = try VaultKey(rawBytes: Data(repeating: 7, count: 32))
        func repo() throws -> MarkdownRepository {
            try MarkdownRepository(owner: "test", vault: vault, generation: 1, directory: root,
                unlocked: { key }, post: { _ in throw MarkdownFile.invalid })
        }
        let files = try repo()
        let input = root.appendingPathComponent("input")
        let bytes = Data(repeating: 42, count: 8 * 1024 * 1024)
        try bytes.write(to: input)
        let ref = try await files.prepareFile(input, name: "test.mov", mime: "video/quicktime")
        let result = try repo().prepared(ref)
        XCTAssertNil(result.upload["bytes"])
        let digest = try XCTUnwrap(result.asset["digest"]?.stringValue)
        let encrypted = files.directory.appendingPathComponent("binary-" + digest)
        XCTAssertEqual(try MarkdownMediaIO.hash(encrypted), digest)
        let output = root.appendingPathComponent("output")
        try MediaCipher(key: key.symmetricKey).decryptFile(at: encrypted, to: output)
        XCTAssertEqual(try Data(contentsOf: output), bytes)
    }

    @MainActor
    func testGeneratedPhotoReopensWithItsMessage() throws {
        let key = try VaultKey(rawBytes: Data(repeating: 7, count: 32))
        let data = Data(repeating: 93, count: 4000)
        let cipher = MediaCipher(key: key.symmetricKey)
        let encrypted = try cipher.sealPhoto(data)
        XCTAssertNil(encrypted.range(of: data))
        XCTAssertEqual(try cipher.openPhoto(encrypted), data)
        XCTAssertEqual(try VaultMedia.decrypt(encrypted, key: key), data)
        XCTAssertThrowsError(try cipher.openPhoto(encrypted.dropLast()))
        var message = ChatMessage(role: .assistant, text: "synthetic beach")
        message.imageRef = VaultFormat.newObjectKey()
        let saved = try VaultRecordMapping.message(message, voice: false, sessionId: nil, key: key)
        XCTAssertFalse(saved.encodedString().contains(message.text))
        XCTAssertEqual(VaultRecordMapping.chatMessage(saved, key: key)?.imageRef, message.imageRef)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = UUID().uuidString
        func repo() throws -> MarkdownRepository {
            try MarkdownRepository(owner: "test", vault: vault, generation: 1, directory: root,
                unlocked: { key }, post: { _ in throw MarkdownFile.invalid })
        }
        message.imageRef = try repo().prepareMedia(data, name: "image.jpg", mime: "image/jpeg")
        let block = try MarkdownTurn.make(message, session: nil).block()
        let reopened = try XCTUnwrap(MarkdownTurn.read(block).first?.model())
        let pair = try repo().prepared(XCTUnwrap(reopened.imageRef))
        let bytes = try XCTUnwrap(pair.upload["bytes"]?.stringValue)
        XCTAssertEqual(try VaultMedia.decrypt(XCTUnwrap(Data(base64Encoded: bytes)), key: key), data)
    }

    private let api = URL(string: "https://api.example.test/v1/vault")!
    private let objectURLs = URL(string: "https://api.example.test/v1/vault/object-urls")!

    private func json(_ value: VaultJSON) -> Data { Data(value.encodedString().utf8) }

    private func body(_ request: URLRequest) throws -> VaultJSON {
        try VaultJSON.parse(try XCTUnwrap(request.httpBody))
    }

    /// Signs whatever is asked: a storage URL per object and the conditional headers a put must carry.
    private static func sign(_ request: URLRequest, suffix: String = "") throws -> RecordingTransport.Answer {
        let asked = try VaultJSON.parse(request.httpBody ?? Data())["objects"]?.arrayValue ?? []
        let objects: [VaultJSON] = asked.map { object in
            let key = object["key"]?.stringValue ?? ""
            let op = object["op"]?.stringValue ?? ""
            var headers = VaultJSONObject()
            if let match = object["ifMatch"]?.stringValue { headers["If-Match"] = .string(match) }
            if object["ifNoneMatch"] != nil || (op == "put" && object["ifMatch"] == nil) { headers["If-None-Match"] = "*" }
            if let type = object["contentType"]?.stringValue { headers["Content-Type"] = .string(type) }
            return [
                "key": .string(key), "op": .string(op), "method": .string(op.uppercased()),
                "url": .string("https://storage.example.test/\(key)?sig=\(op)\(suffix)"),
                "headers": .object(headers), "expiresAtMs": 2_000_000_000_000,
            ]
        }
        return .init(body: Data(VaultJSON.object(["objects": .array(objects)]).encodedString().utf8))
    }

    private func store(_ transport: RecordingTransport, account: TestBox<String?>, generation: Int? = 3) -> (SignedURLVaultObjectStore, VaultAccountGate) {
        let gate = VaultAccountGate(account: "alice", currentAccount: { account.value })
        let store = SignedURLVaultObjectStore(
            endpoint: objectURLs, gate: gate, storageGeneration: { generation }, token: { _ in "token-1" },
            transport: transport, now: { 1_900_000_000_000 })
        return (store, gate)
    }

    // MARK: Signed URL store

    func testPutSendsExactlyTheReturnedHeadersAndMaps412() async throws {
        let transport = RecordingTransport { request, _ in
            if request.url?.host == "api.example.test" { return try Self.sign(request) }
            if request.url?.path == "/vault/current" { return .init(status: 412) }
            return .init(status: 200, headers: ["ETag": "\"abc\""])
        }
        let (store, _) = store(transport, account: TestBox("alice"))
        let etag = try await store.put("vault/segments/ab/one", bytes: Data([1, 2, 3]), condition: .ifNoneMatch)
        XCTAssertEqual(etag, "\"abc\"")

        let signing = transport.requests[0]
        XCTAssertEqual(signing.value(forHTTPHeaderField: "X-Argo-Vault-Format"), "1", "the URL request states the format")
        XCTAssertEqual(signing.value(forHTTPHeaderField: "Authorization"), "Bearer token-1")
        let asked = try body(signing)
        XCTAssertEqual(asked["storageGeneration"]?.safeInt, 3)
        XCTAssertEqual(asked["objects"]?.arrayValue?.first?["ifNoneMatch"]?.stringValue, "*")
        XCTAssertEqual(asked["objects"]?.arrayValue?.first?["contentType"]?.stringValue, "application/octet-stream")

        let upload = transport.requests[1]
        XCTAssertEqual(upload.httpMethod, "PUT")
        XCTAssertEqual(upload.httpBody, Data([1, 2, 3]))
        XCTAssertEqual(upload.allHTTPHeaderFields, ["If-None-Match": "*", "Content-Type": "application/octet-stream"],
                       "storage gets the signed headers and nothing else: no token, no format header")

        do {
            _ = try await store.put("vault/current", bytes: Data("{}".utf8), condition: .ifMatch("\"old\""))
            XCTFail("a refused condition must throw")
        } catch {
            XCTAssertEqual(error as? VaultError, .preconditionFailed(key: "vault/current", status: 412))
        }
        let pointer = try XCTUnwrap(transport.requests.last)
        XCTAssertEqual(pointer.allHTTPHeaderFields, ["If-Match": "\"old\"", "Content-Type": "application/json"])
    }

    func testURLsAreSignedInBatchesOfAtMostOneHundred() async throws {
        let transport = RecordingTransport { request, _ in
            if request.url?.host == "api.example.test" { return try Self.sign(request) }
            return .init(status: 200, body: Data("x".utf8), headers: ["ETag": "\"e\""])
        }
        let (store, _) = store(transport, account: TestBox("alice"))
        let keys = (0..<230).map { "vault/segments/aa/\($0)" }
        let objects = try await store.getMany(keys)
        XCTAssertEqual(objects.count, 230)
        XCTAssertTrue(objects.allSatisfy { $0?.etag == "\"e\"" })
        let signing = transport.requests.filter { $0.url?.host == "api.example.test" }
        XCTAssertEqual(try signing.map { try body($0)["objects"]?.arrayValue?.count ?? 0 }, [100, 100, 30])
        XCTAssertEqual(transport.requests.filter { $0.url?.host == "storage.example.test" }.count, 230)
        // A read URL is reused while it is valid.
        _ = try await store.get(keys[0])
        XCTAssertEqual(transport.requests.filter { $0.url?.host == "api.example.test" }.count, 3)
    }

    func testAnExpiredURLIsRefreshedOnceOnly() async throws {
        let signed = TestBox(0)
        let transport = RecordingTransport { request, _ in
            if request.url?.host == "api.example.test" {
                signed.update { $0 += 1 }
                return try Self.sign(request, suffix: "-\(signed.value)")
            }
            // The first URL has expired; the second is good.
            if request.url?.query == "sig=get-1" { return .init(status: 403) }
            return .init(status: 200, body: Data("ok".utf8), headers: ["ETag": "\"e\""])
        }
        let (store, _) = store(transport, account: TestBox("alice"))
        let object = try await store.get("vault/vault.json")
        XCTAssertEqual(object?.bytes, Data("ok".utf8))
        XCTAssertEqual(signed.value, 2)

        let always403 = RecordingTransport { request, _ in
            request.url?.host == "api.example.test" ? try Self.sign(request) : .init(status: 403)
        }
        let (refused, _) = self.store(always403, account: TestBox("alice"))
        do {
            _ = try await refused.get("vault/vault.json")
            XCTFail("a second 403 is a failure")
        } catch {
            XCTAssertEqual(error as? VaultCatalogError, .storage(key: "vault/vault.json", op: "get", status: 403))
        }
        XCTAssertEqual(always403.requests.count, 4, "one refresh, then stop")
        let missing = RecordingTransport { request, _ in
            request.url?.host == "api.example.test" ? try Self.sign(request) : .init(status: 404)
        }
        let (empty, _) = self.store(missing, account: TestBox("alice"))
        let none = try await empty.get("vault/current")
        XCTAssertNil(none)
    }

    func testNothingIsSentAfterSignOutOrAccountChange() async throws {
        let account = TestBox<String?>("alice")
        let transport = RecordingTransport { request, _ in
            if request.url?.host == "api.example.test" { return try Self.sign(request) }
            // The account changes while the storage request is in flight.
            if request.url?.path == "/vault/segments/aa/late" { account.value = "bob" }
            return .init(status: 200, body: Data("secret".utf8), headers: ["ETag": "\"e\""])
        }
        let (store, _) = store(transport, account: account)
        _ = try await store.get("vault/vault.json")
        let sentWhileSignedIn = transport.requests.count

        do {
            _ = try await store.get("vault/segments/aa/late")
            XCTFail("an answer for another account must be discarded")
        } catch {
            XCTAssertEqual(error as? VaultCatalogError, .accountChanged)
        }
        let afterChange = transport.requests.count
        XCTAssertEqual(afterChange, sentWhileSignedIn + 2)

        // Even when the first account signs in again, this store stays closed.
        account.value = "alice"
        for attempt in 0..<3 {
            do {
                if attempt == 0 { _ = try await store.get("vault/vault.json") }
                if attempt == 1 { _ = try await store.put("vault/segments/aa/x", bytes: Data(), condition: .ifNoneMatch) }
                if attempt == 2 { _ = try await store.getMany(["a", "b"]) }
                XCTFail("a closed store must refuse")
            } catch {
                XCTAssertEqual(error as? VaultCatalogError, .accountChanged)
            }
        }
        XCTAssertEqual(transport.requests.count, afterChange, "nothing was sent")

        let signedOut = TestBox<String?>(nil)
        let quiet = RecordingTransport { _, _ in .init() }
        let (other, _) = self.store(quiet, account: signedOut)
        do {
            _ = try await other.get("vault/vault.json")
            XCTFail("signed out: nothing may be sent")
        } catch {
            XCTAssertEqual(error as? VaultCatalogError, .accountChanged)
        }
        XCTAssertTrue(quiet.requests.isEmpty)
    }

    func testTheObjectURLRouteRefusalsAreTyped() async throws {
        let transport = RecordingTransport { _, index in
            let answers: [(Int, VaultJSON)] = [
                (409, ["error": "stale_generation", "storageGeneration": 4]),
                (423, ["error": "writes_paused"]),
                (426, ["error": "client_update_required", "minFormatVersion": 2]),
                (503, ["error": "vault_unavailable"]),
            ]
            return .init(status: answers[index].0, body: Data(answers[index].1.encodedString().utf8))
        }
        let (store, _) = store(transport, account: TestBox("alice"))
        var seen: [VaultCatalogError] = []
        for _ in 0..<4 {
            do {
                _ = try await store.put("vault/segments/aa/x", bytes: Data(), condition: .ifNoneMatch)
            } catch let error as VaultCatalogError {
                seen.append(error)
            }
        }
        XCTAssertEqual(seen, [
            .staleGeneration(storageGeneration: 4), .writesPaused, .clientUpdateRequired(minFormatVersion: 2),
            .unavailable(status: 503),
        ])
        XCTAssertEqual(transport.requests.count, 4, "storage is never contacted without a signed URL")
    }

    // MARK: Catalog client

    @MainActor
    func testFileModeCreatesAndUpdatesWithoutReadingTheVault() async throws {
        let h = try await VaultSyncHarness()
        let id = h.vaultId
        let transport = RecordingTransport { request, index in
            let account: VaultJSON = ["backend": "vault", "vaultId": .string(id), "storageGeneration": 1,
                                      "minFormatVersion": 2, "fileMode": true, "headRevision": 952]
            if index == 0 { return .init(body: Data(account.encodedString().utf8)) }
            XCTAssertEqual(request.url?.lastPathComponent, "files")
            let data = try XCTUnwrap(request.httpBody)
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("hidden body"))
            let json = try VaultJSON.parse(data)
            XCTAssertNil(json["manifestKey"])
            XCTAssertNil(json["pointer"])
            let files = try XCTUnwrap(json["files"]?.arrayValue)
            XCTAssertEqual(files.count, 1)
            XCTAssertEqual(files.first?["base"]?.safeInt, index - 1)
            XCTAssertEqual(files.first?["row"]?["itemId"]?.stringValue, "fixed-id")
            return .init(body: Data(#"{"committed":true}"#.utf8))
        }
        let key = h.key
        let pending = try VaultPendingOperationStore(uid: h.uid, directory: h.root)
        let catalog = client(transport)
        let engine = try VaultSyncEngine(uid: h.uid, vaultId: id, storageGeneration: 1, store: h.storage,
            catalog: catalog, pending: pending, deviceId: try await pending.deviceId(), key: { key }, autoDrain: false)
        await engine.start()
        let session = VaultSession(uid: h.uid, vaultId: id, store: h.storage, catalog: catalog, engine: engine, key: { key })
        let journal = VaultJournalRepository(session: session)
        let date = Date()
        for text in ["hidden body", "offline hidden body", "edited hidden body"] {
            try await journal.save(JournalEntry(id: "fixed-id", userId: h.uid, type: .text, title: "Private",
                                               createdAt: date, updatedAt: date, content: text, processingStatus: .ready))
            if text == "offline hidden body" { continue }
            let status = await engine.drain()
            XCTAssertEqual(status.pending, 0)
        }
        XCTAssertEqual(transport.requests.count, 4)
        XCTAssertEqual(session.stats.itemLookups, 0)
        let snapshot = await engine.snapshot
        XCTAssertNil(snapshot)
        let file = try body(XCTUnwrap(transport.requests.last))["files"]?.arrayValue?.first
        let encrypted = try XCTUnwrap(file?["envelope"])
        let bytes = Data(encrypted.encodedString().utf8)
        let name = "vault/items/" + VaultHash.sha256Hex(Data("fixed-id".utf8)) + "/3/" + VaultHash.sha256Hex(bytes)
        let rows = try VaultCatalogDelta.openRecordObject(key: key, vaultId: id, objectKey: name, bytes: bytes)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(try h.open(rows.first?.field("content")), "edited hidden body")
        XCTAssertThrowsError(try VaultCatalogDelta.openRecordObject(key: key, vaultId: id,
            objectKey: name.replacingOccurrences(of: "/3/", with: "/4/"), bytes: bytes))
    }

    @MainActor
    func testOneRequestPerSaveAfterOpeningVault() async throws {
        let h = try await VaultSyncHarness()
        let id = h.vaultId
        let transport = RecordingTransport { request, index in
            if index == 0 {
                XCTAssertEqual(request.url?.lastPathComponent, "account")
                let account: VaultJSON = ["backend": "vault", "vaultId": .string(id), "storageGeneration": 1,
                                          "headRevision": 0, "supportsSave": true, "supportsCallSave": true]
                return .init(body: Data(account.encodedString().utf8))
            }
            XCTAssertEqual(request.url?.lastPathComponent, "save")
            XCTAssertEqual(request.httpMethod, "POST")
            let body = try VaultJSON.parse(try XCTUnwrap(request.httpBody))
            XCTAssertEqual(body["objects"]?.arrayValue?.count, index == 4 ? 3 : 2)
            if index == 4 {
                let audio = try XCTUnwrap(body["objects"]?.arrayValue?.first)
                XCTAssertTrue(try XCTUnwrap(Data(base64Encoded: audio["data"]?.stringValue ?? "")).starts(with: Data("LLM1".utf8)))
                XCTAssertEqual(body["delta"]?.arrayValue?.first?["refs"]?.arrayValue?.first, audio["key"])
            }
            XCTAssertEqual(body["delta"]?.arrayValue?.count, index == 1 ? 1 : index == 2 ? 3 : index == 3 ? 24 : 2)
            XCTAssertEqual(body["expectedPredecessor"]?.safeInt, index - 1)
            XCTAssertEqual(body["ifMatch"], index == 1 ? .null : .string("\"etag\""))
            let reply: VaultJSON = ["committed": true, "revision": .int(index), "pointerEtag": .string("\"etag\"")]
            return .init(body: Data(reply.encodedString().utf8))
        }
        let pending = try VaultPendingOperationStore(uid: h.uid, directory: h.root)
        let key = h.key
        let catalog = client(transport)
        let engine = try VaultSyncEngine(uid: h.uid, vaultId: id, storageGeneration: 1, store: h.storage,
            catalog: catalog, pending: pending, deviceId: try await pending.deviceId(), key: { key }, autoDrain: false)
        await engine.start()
        _ = try await engine.head()
        let session = VaultSession(uid: h.uid, vaultId: id, store: h.storage, catalog: catalog, engine: engine, key: { key })
        let journal = VaultJournalRepository(session: session)
        let date = Date()
        try await journal.save(JournalEntry(id: "a", userId: h.uid, type: .text, title: "Private",
                                            createdAt: date, updatedAt: date, content: "Text", processingStatus: .ready))
        let first = await engine.drain()
        XCTAssertEqual(first.pending, 0)
        XCTAssertEqual(transport.requests.count, 2)
        let facts = ["one", "two"].map {
            UserFact(id: $0, category: .person, subject: "Person", statement: "Statement", status: .active,
                     origin: .extracted, userAuthored: false, evidence: ["journal:a"], firstObservedAt: date,
                     lastConfirmedAt: date, validFrom: nil, validTo: nil, supersededBy: nil, proposal: nil,
                     createdAt: date, updatedAt: date, model: "demo", promptVersion: 3, memoryKind: .semantic,
                     importance: 7, beatLinks: [])
        }
        try await VaultUserFactRepository(session: session).saveBatch(facts, progress: UserFactExtractionState())
        let second = await engine.drain()
        XCTAssertEqual(second.pending, 0)
        XCTAssertEqual(transport.requests.count, 3)
        for i in 0..<4 {
            try await journal.save(JournalEntry(id: "queued-\(i)", userId: h.uid, type: .text, title: "Private",
                                                createdAt: date, updatedAt: date, content: "Text", processingStatus: .ready))
        }
        // The same mix as a device recovering 39 unacknowledged operations.
        for (spec, count, distinct) in [(VaultDocumentSpec.factState, 3, 1), (.userFact, 13, 13), (.dailyReport, 12, 4)] {
            for i in 0..<count {
                let draft = try VaultDocumentMapping.record(spec, documentId: "doc-\(i % distinct)",
                    data: ["createdAt": VaultDocumentMapping.timestamp(ms: h.tick()), "sequence": i])
                try await engine.enqueue([VaultDocumentMapping.replace(draft)])
            }
        }
        let previous = Chat(id: "earlier-call", userId: h.uid, kind: .voice, title: "Earlier",
                            createdAt: date, lastMessageAt: date)
        let initial = try VaultRecordMapping.conversationRecord(previous, key: key)
        try await engine.enqueue([VaultDocumentMapping.replace(initial)])
        for i in 0..<4 {
            let msg = try VaultRecordMapping.message(ChatMessage(role: .user, text: "Turn \(i)"),
                                                     voice: true, sessionId: nil, key: key)
            try await engine.enqueue([.appendMessages(conversationId: previous.id, messages: [msg], onlyIfEmpty: false)])
        }
        for i in 0..<2 {
            var patch = VaultRecordPatch()
            patch.meta["progress"] = .int(i)
            try await session.stagePatch(initial.json, itemType: "conversation", patch: patch, onDivergence: .overwrite)
        }
        let before = await engine.pendingOperations()
        XCTAssertEqual(before.count, 39)
        let caughtUp = await engine.drain()
        XCTAssertEqual(caughtUp.pending, 0)
        XCTAssertEqual(transport.requests.count, 4)
        let chats = VaultChatRepository(session: session, voiceTurnDirectory: h.root.appendingPathComponent("turns"), combineCalls: true)
        let call = try await chats.createChat(kind: .voice, title: "Call")
        XCTAssertTrue(call.id.hasPrefix("live-"))
        try chats.stageVoiceTurn(ChatMessage(role: .user, text: "First private turn"), chatId: call.id)
        try chats.stageVoiceTurn(ChatMessage(role: .assistant, text: "Second private turn"), chatId: call.id)
        let during = await engine.pendingOperations()
        XCTAssertTrue(during.isEmpty)
        XCTAssertEqual(transport.requests.count, 4)
        let audio = h.root.appendingPathComponent("sample.m4a")
        try Data("fake audio".utf8).write(to: audio)
        try await chats.finishLiveCall(call, recording: VoiceCallRecording(fileURL: audio, durationSeconds: 3))
        let staged = await engine.pendingOperations()
        XCTAssertEqual(staged.count, 1)
        XCTAssertEqual(staged.first?.mutations.count, 2)
        let ended = await engine.drain()
        XCTAssertEqual(ended.pending, 0)
        XCTAssertEqual(transport.requests.count, 5)
        XCTAssertEqual(session.stats.itemLookups, 0)
    }

    private func client(_ transport: RecordingTransport, account: TestBox<String?> = TestBox("alice")) -> URLSessionCatalogClient {
        URLSessionCatalogClient(
            baseURL: api, gate: VaultAccountGate(account: "alice", currentAccount: { account.value }),
            deviceId: "ios-device-1", token: { refresh in refresh ? "token-2" : "token-1" }, transport: transport)
    }

    private var commit: VaultCommitRequest {
        VaultCommitRequest(
            operationId: "7b1d6c1e-0000-4000-8000-000000000001", storageGeneration: 1, expectedPredecessor: 41, revision: 42,
            manifestKey: "vault/manifests/000000000042-x", manifestSha256: String(repeating: "a", count: 64),
            delta: [VaultDeltaRow(itemId: "e1", itemType: "entry", entryType: "voice", createdAtMs: 5, updatedAtMs: 6,
                                  deleted: false, segmentKey: "vault/segments/ab/x", refs: ["journals/e1/a.m4a"])])
    }

    func testCommitCarriesTheFormatAndDeviceHeaders() async throws {
        let transport = RecordingTransport { _, _ in
            .init(body: Data(#"{"committed":true,"revision":42,"cursor":42,"replayed":true}"#.utf8))
        }
        let response = try await client(transport).commitRevision(commit)
        XCTAssertEqual(response, VaultCommitResponse(committed: true, revision: 42, cursor: 42, replayed: true))
        let request = transport.requests[0]
        XCTAssertEqual(request.url?.absoluteString, "https://api.example.test/v1/vault/revisions")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Argo-Vault-Format"), "1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Argo-Device-Id"), "ios-device-1")
        let sent = try body(request)
        XCTAssertEqual(sent["operationId"]?.stringValue, commit.operationId)
        XCTAssertEqual(sent["expectedPredecessor"]?.safeInt, 41)
        XCTAssertEqual(sent["delta"]?.arrayValue?.first?["entryType"]?.stringValue, "voice")
        XCTAssertEqual(sent["delta"]?.arrayValue?.first?["refs"]?.arrayValue?.first?.stringValue, "journals/e1/a.m4a")
        XCTAssertNil(sent["uid"], "the owner is the token, never a body field")
    }

    func testRateLimitAndEdge503BackOffBeforeReadingAgain() async throws {
        let transport = RecordingTransport { _, index in
            if index == 0 { return .init(status: 429, headers: ["Retry-After": "1"]) }
            if index == 1 { return .init(status: 503, body: Data("<html>".utf8)) }
            return .init(body: Data(#"{"refs":[],"headRevision":1}"#.utf8))
        }
        let start = ContinuousClock.now
        _ = try await client(transport).timeline(type: .conversation, before: nil, limit: 20)
        XCTAssertGreaterThanOrEqual(start.duration(to: .now), .seconds(3))
        XCTAssertEqual(transport.requests.count, 3)
        XCTAssertTrue(transport.requests.allSatisfy { $0.url?.query?.contains("order=activity") == true })
    }

    func testEveryDocumentedRefusalIsATypedError() async throws {
        let answers: [(Int, String, VaultCatalogError)] = [
            (409, #"{"error":"predecessor_mismatch","headRevision":44}"#, .predecessorMismatch(headRevision: 44)),
            (409, #"{"error":"stale_generation","storageGeneration":2}"#, .staleGeneration(storageGeneration: 2)),
            (423, #"{"error":"writes_paused"}"#, .writesPaused),
            (426, #"{"error":"client_update_required","minFormatVersion":2}"#, .clientUpdateRequired(minFormatVersion: 2)),
            (503, #"{"error":"vault_unavailable"}"#, .unavailable(status: 503)),
            (500, "not json", .http(status: 500, code: "http_500")),
        ]
        for (status, text, expected) in answers {
            let transport = RecordingTransport { _, _ in .init(status: status, body: Data(text.utf8)) }
            do {
                _ = try await client(transport).commitRevision(commit)
                XCTFail("status \(status) must throw")
            } catch {
                XCTAssertEqual(error as? VaultCatalogError, expected)
            }
        }
        let offline = RecordingTransport { _, _ in throw URLError(.notConnectedToInternet) }
        do {
            _ = try await client(offline).getAccount()
            XCTFail("offline must throw")
        } catch VaultCatalogError.network {
        }
    }

    func testReadsParseTheDocumentedShapesAndRefreshTheTokenOnce() async throws {
        let transport = RecordingTransport { request, index in
            if index == 0 { return .init(status: 401) }
            switch request.url?.path {
            case "/v1/vault/account":
                return .init(body: Data(#"{"backend":"vault","migrationState":"switched","storageGeneration":1,"storageKind":"argo_s3","vaultId":"v-1","headRevision":42,"headManifestSha256":"ab","writesPaused":false,"minFormatVersion":1,"root":"users/alice/"}"#.utf8))
            case "/v1/vault/timeline":
                return .init(body: Data(#"{"refs":[{"itemId":"e1","entryType":"voice","createdAtMs":1765700000000,"revision":42,"segmentKey":"vault/segments/ab/x","thumbnailRef":null}],"next":"1765612800000.e1","headRevision":42}"#.utf8))
            default:
                return .init(body: Data(#"{"refs":[]}"#.utf8))
            }
        }
        let client = client(transport)
        let account = try await client.getAccount()
        XCTAssertEqual(account.vaultId, "v-1")
        XCTAssertEqual(account.headRevision, 42)
        XCTAssertTrue(account.isVault)
        XCTAssertEqual(transport.requests.map { $0.value(forHTTPHeaderField: "Authorization") }, ["Bearer token-1", "Bearer token-2"])
        XCTAssertNil(transport.requests[0].value(forHTTPHeaderField: "X-Argo-Device-Id"))

        let page = try await client.timeline(type: .entry, before: "1765700000000.e0", limit: 50)
        XCTAssertEqual(page.refs.first?.itemId, "e1")
        XCTAssertEqual(page.next, "1765612800000.e1")
        let query = try XCTUnwrap(URLComponents(url: try XCTUnwrap(transport.requests.last?.url), resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(query.first { $0.name == "limit" }?.value, "20", "a page is never larger than 20")
        XCTAssertEqual(query.first { $0.name == "before" }?.value, "1765700000000.e0")

        let before = transport.requests.count
        _ = try await client.items(ids: (0..<250).map { "id-\($0)" })
        XCTAssertEqual(transport.requests.count - before, 3, "IDs are asked for 100 at a time")

        let firestore = RecordingTransport { _, _ in .init(body: Data(#"{"backend":"firestore","migrationState":"none"}"#.utf8)) }
        let old = try await self.client(firestore).getAccount()
        XCTAssertFalse(old.isVault)
    }

    func testTheCatalogClientSendsNothingForAnotherAccount() async throws {
        let account = TestBox<String?>("bob")
        let transport = RecordingTransport { _, _ in .init(body: Data("{}".utf8)) }
        let client = client(transport, account: account)
        do {
            _ = try await client.getAccount()
            XCTFail("another account is signed in")
        } catch {
            XCTAssertEqual(error as? VaultCatalogError, .accountChanged)
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }
}

extension VaultSyncTransportTests {
    func testMarkdownRequiresExplicitCapabilitySeparateFromFileMode() throws {
        var body: VaultJSONObject = ["backend": "vault", "vaultId": "fixture", "storageKind": "argo_s3",
                                     "storageGeneration": 3, "headRevision": 0]
        XCTAssertNil(try URLSessionCatalogClient.parseAccount(.object(body)).documentFormat)
        body["documentFormat"] = "argo-md/1"
        XCTAssertEqual(try URLSessionCatalogClient.parseAccount(.object(body)).documentFormat, "argo-md/1")
        body["fileMode"] = true
        XCTAssertThrowsError(try URLSessionCatalogClient.parseAccount(.object(body)))
        body["fileMode"] = false
        body["documentFormat"] = "argo-md/2"
        XCTAssertThrowsError(try URLSessionCatalogClient.parseAccount(.object(body)))
    }
}

@MainActor
final class JournalScreenTests: XCTestCase {
    func testKeepsScreenAwakeAcrossSuspensionAndRestoresOnSuccess() async {
        let app = UIApplication.shared
        let previous = app.isIdleTimerDisabled
        defer { app.isIdleTimerDisabled = previous }
        for initial in [false, true] {
            app.isIdleTimerDisabled = initial
            await JournalArchive.withScreenAwake {
                await Task.yield()
                XCTAssertTrue(app.isIdleTimerDisabled)
            }
            XCTAssertEqual(app.isIdleTimerDisabled, initial)
        }
    }

    func testCancellationRestoresAutoLock() async {
        let app = UIApplication.shared
        let previous = app.isIdleTimerDisabled
        defer { app.isIdleTimerDisabled = previous }
        app.isIdleTimerDisabled = false
        do {
            try await JournalArchive.withScreenAwake {
                XCTAssertTrue(app.isIdleTimerDisabled)
                throw CancellationError()
            }
        } catch is CancellationError {
            XCTAssertFalse(app.isIdleTimerDisabled)
        } catch { XCTFail("Unexpected error") }
    }
}
