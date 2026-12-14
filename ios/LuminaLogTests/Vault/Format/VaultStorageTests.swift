import XCTest
@testable import LuminaLog

/// The object store conditions, the commit protocol and the resolution rules,
/// on vaults this codec writes itself.
final class VaultStorageTests: XCTestCase {

    private let key = try! VaultKey(rawBytes: Data((0..<32).map { UInt8($0) }))

    private func entry(_ id: String, title: String, at ms: Int = 1_765_800_000_000, undelete: Bool = false,
                       attachments: [VaultAttachment] = []) throws -> VaultRecordDraft {
        .entry(id: id, createdAtMs: ms, updatedAtMs: ms, entryType: "text",
               fields: [("title", try key.seal(title, aad: "journals.title")),
                        ("content", try key.seal("Body of \(title)", aad: "journals.content"))],
               attachments: attachments, undelete: undelete)
    }

    private func newVault(_ store: VaultObjectStore, recoveryCode: String = "ABCD-2345") async throws -> VaultSnapshot {
        try await VaultStorage.createVault(
            store: store, key: key, createdAtMs: 1_765_800_000_000,
            keySlots: [VaultFormat.recoverySlot: VaultCodec.wrapForRecoveryCode(key: key, recoveryCode: recoveryCode)])
    }

    @discardableResult
    private func commit(_ store: VaultObjectStore, _ base: VaultSnapshot, _ records: [VaultRecordDraft], op: String,
                        objects: [(key: String, bytes: Data)] = [], checkpoint: Bool? = nil,
                        file: StaticString = #filePath, line: UInt = #line) async throws -> VaultSnapshot {
        let result = try await VaultStorage.commit(
            store: store, key: key, base: base,
            input: VaultCommitInput(records: records, operationId: op, deviceId: "test-device",
                                    committedAtMs: 1_765_800_000_000, objects: objects, checkpoint: checkpoint))
        guard case .committed(let revision, let snapshot) = result else {
            XCTFail("Expected a commit, got \(result)", file: file, line: line)
            throw VaultError.storage("conflict")
        }
        XCTAssertEqual(revision, base.revision + 1, file: file, line: line)
        // What commit returns is what a fresh read sees.
        let fresh = try await VaultStorage.read(store: store, key: key, lastSeen: base.lastSeen)
        XCTAssertEqual(fresh, snapshot, file: file, line: line)
        return snapshot
    }

    // MARK: - Object store conditions

    func testInMemoryStoreHonoursConditions() async throws {
        let store = InMemoryVaultObjectStore()
        let a = Data("a".utf8), b = Data("b".utf8)

        let missing = try await store.get("x")
        XCTAssertNil(missing)
        let etagA = try await store.put("x", bytes: a, condition: .ifNoneMatch)
        XCTAssertEqual(etagA, VaultEtag.content(a))
        let stored = try await store.get("x")
        XCTAssertEqual(stored, VaultStoredObject(bytes: a, etag: etagA))

        // If-None-Match: * on an existing key.
        let exists = await vaultError(try await store.put("x", bytes: b, condition: .ifNoneMatch))
        XCTAssertEqual(exists, .preconditionFailed(key: "x", status: 412))
        // If-Match with a stale etag, and on a key that does not exist.
        let stale = await vaultError(try await store.put("x", bytes: b, condition: .ifMatch(VaultEtag.content(b))))
        XCTAssertEqual(stale?.isPreconditionFailed, true)
        let absent = await vaultError(try await store.put("y", bytes: b, condition: .ifMatch(etagA)))
        XCTAssertEqual(absent?.isPreconditionFailed, true)

        // A refused put changes nothing and is not counted.
        let unchanged = try await store.get("x")
        XCTAssertEqual(unchanged?.bytes, a)
        let afterRefusals = await store.writes
        XCTAssertEqual(afterRefusals, 1)
        let noY = try await store.get("y")
        XCTAssertNil(noY)

        // If-Match with the current etag replaces the object and gives a new etag.
        let etagB = try await store.put("x", bytes: b, condition: .ifMatch(etagA))
        XCTAssertNotEqual(etagB, etagA)
        let replaced = try await store.get("x")
        XCTAssertEqual(replaced?.bytes, b)
        let reused = await vaultError(try await store.put("x", bytes: a, condition: .ifMatch(etagA)))
        XCTAssertEqual(reused?.isPreconditionFailed, true)

        try await store.put("vault/segments/ab/2", bytes: a, condition: .none)
        try await store.put("vault/segments/ab/1", bytes: a, condition: .none)
        try await store.put("vault/manifests/1", bytes: a, condition: .none)
        let listed = try await store.list(prefix: "vault/segments/")
        XCTAssertEqual(listed, ["vault/segments/ab/1", "vault/segments/ab/2"])
        let all = try await store.list(prefix: "")
        XCTAssertEqual(all.count, 4)
        let writes = await store.writes
        XCTAssertEqual(writes, 5)
    }

    func testDirectoryStoreHonoursConditionsAndRejectsEscapingKeys() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vault-dir-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DirectoryVaultObjectStore(root: root)
        let a = Data("a".utf8), b = Data("b".utf8)

        let etagA = try await store.put("vault/current", bytes: a, condition: .ifNoneMatch)
        let exists = await vaultError(try await store.put("vault/current", bytes: b, condition: .ifNoneMatch))
        XCTAssertEqual(exists?.isPreconditionFailed, true)
        let stale = await vaultError(try await store.put("vault/current", bytes: b, condition: .ifMatch("\"nope\"")))
        XCTAssertEqual(stale?.isPreconditionFailed, true)
        let absent = await vaultError(try await store.put("vault/other", bytes: b, condition: .ifMatch(etagA)))
        XCTAssertEqual(absent?.isPreconditionFailed, true)
        let unchanged = try await store.get("vault/current")
        XCTAssertEqual(unchanged?.bytes, a)
        try await store.put("vault/current", bytes: b, condition: .ifMatch(etagA))
        let replaced = try await store.get("vault/current")
        XCTAssertEqual(replaced?.bytes, b)
        try await store.put("journals/e1/audio.m4a", bytes: a, condition: .ifNoneMatch)
        let listed = try await store.list(prefix: "")
        XCTAssertEqual(listed, ["journals/e1/audio.m4a", "vault/current"])
        let underVault = try await store.list(prefix: "vault/")
        XCTAssertEqual(underVault, ["vault/current"])

        for bad in ["../outside", "/absolute", "a//b", "a/./b", "a\\b", ""] {
            let error = await vaultError(try await store.put(bad, bytes: a, condition: .none))
            XCTAssertEqual(error?.isFormat, true, bad)
        }
        let readOnly = DirectoryVaultObjectStore(root: root, readOnly: true)
        let refused = await vaultError(try await readOnly.put("vault/x", bytes: a, condition: .none))
        XCTAssertEqual(refused, .storage("This directory store is read-only"))
    }

    // MARK: - Commit

    func testCommitWritesSegmentManifestThenPointerAndChainsHashes() async throws {
        let store = InMemoryVaultObjectStore()
        let empty = try await newVault(store)
        XCTAssertEqual(empty.revision, 0)
        let fresh = try await VaultStorage.read(store: store, key: key)
        XCTAssertEqual(fresh, empty)

        let first = try await commit(store, empty, [try entry("e1", title: "One"), try entry("e2", title: "Two")], op: "op-1")
        XCTAssertEqual(first.revision, 1)
        XCTAssertNil(first.manifest?.previous)
        XCTAssertEqual(first.manifest?.segments.count, 1)
        XCTAssertEqual(first.pointer?.manifestKey, "vault/manifests/000000000001-op-1")
        XCTAssertEqual(first.state.counts, ["entry": 2])

        let second = try await commit(store, first, [try entry("e1", title: "One, edited")], op: "op-2")
        XCTAssertEqual(second.manifest?.previous, VaultManifestLink(revision: 1, manifestSha256: try XCTUnwrap(first.pointer?.manifestSha256)))
        XCTAssertEqual(second.manifest?.segments.map(\.firstRevision), [1, 2])
        XCTAssertEqual(second.state.liveRecord(id: "e1")?.rev, 2)
        XCTAssertEqual(try key.open(try XCTUnwrap(second.state.liveRecord(id: "e1")?.field("title"))), "One, edited")
        XCTAssertEqual(second.state.liveRecord(id: "e2")?.rev, 1)

        // A forced checkpoint captures the base state; the manifest then lists only the new segment.
        let third = try await commit(store, second, [try entry("e3", title: "Three")], op: "op-3", checkpoint: true)
        XCTAssertEqual(third.manifest?.checkpoint?.revision, 2)
        XCTAssertEqual(third.manifest?.segments.map(\.firstRevision), [3])
        XCTAssertEqual(third.state.counts, ["entry": 3])

        // The stored pointer's seal is the reference string, sealed under vault.v1.pointer.
        let pointer = try XCTUnwrap(third.pointer)
        XCTAssertEqual(try key.openEnvelope(pointer.seal, aad: "vault.v1.pointer"),
                       "\(third.header.vaultId)|1|3|\(pointer.manifestSha256)")
        let manifestBytes = try await store.get(pointer.manifestKey)
        XCTAssertEqual(VaultHash.sha256Hex(try XCTUnwrap(manifestBytes?.bytes)), pointer.manifestSha256)
    }

    func testConcurrentCommitReturnsATypedConflictAndChangesNothing() async throws {
        let store = InMemoryVaultObjectStore()
        let base = try await commit(store, try await newVault(store), [try entry("e1", title: "One")], op: "op-1")

        // Two devices read the same head. The first one commits.
        let winner = try await commit(store, base, [try entry("e2", title: "From A")], op: "op-a")
        let result = try await VaultStorage.commit(
            store: store, key: key, base: base,
            input: VaultCommitInput(records: [try entry("e3", title: "From B")], operationId: "op-b", deviceId: "b", committedAtMs: 2))
        guard case .conflict(let conflict) = result else { return XCTFail("Expected a conflict, got \(result)") }
        XCTAssertEqual(conflict.httpStatus, 412)
        XCTAssertEqual(conflict.baseRevision, 1)
        XCTAssertEqual(conflict.attemptedRevision, 2)
        XCTAssertEqual(conflict.orphanedKeys.count, 2)
        XCTAssertEqual(conflict.orphanedKeys.last, "vault/manifests/000000000002-op-b")

        // The head is still the winner's, and the loser's record is not visible.
        let head = try await VaultStorage.read(store: store, key: key, lastSeen: winner.lastSeen)
        XCTAssertEqual(head, winner)
        XCTAssertNil(head.state.liveRecord(id: "e3"))

        // Rebase on the new head and retry with the same operation id and a new revision.
        let retried = try await commit(store, head, [try entry("e3", title: "From B")], op: "op-b")
        XCTAssertEqual(retried.revision, 3)
        XCTAssertEqual(retried.pointer?.manifestKey, "vault/manifests/000000000003-op-b")
        XCTAssertEqual(Set(retried.state.entries.map(\.id)), ["e1", "e2", "e3"])
    }

    func testFirstCommitUsesIfNoneMatchSoTwoFirstWritersConflict() async throws {
        let store = InMemoryVaultObjectStore()
        let empty = try await newVault(store)
        _ = try await commit(store, empty, [try entry("e1", title: "One")], op: "op-a")
        let result = try await VaultStorage.commit(
            store: store, key: key, base: empty,
            input: VaultCommitInput(records: [try entry("e2", title: "Two")], operationId: "op-b", deviceId: "b", committedAtMs: 2))
        guard case .conflict(let conflict) = result else { return XCTFail("Expected a conflict") }
        XCTAssertEqual(conflict.baseRevision, 0)
    }

    func testCommitRefusalsHappenBeforeAnyWrite() async throws {
        let store = InMemoryVaultObjectStore()
        let base = try await commit(store, try await newVault(store), [try entry("e1", title: "One")], op: "op-1")
        let before = await store.writes

        func refused(_ records: [VaultRecordDraft], op: String = "op-x", objects: [(key: String, bytes: Data)] = []) async -> VaultError? {
            await vaultError(try await VaultStorage.commit(
                store: store, key: key, base: base,
                input: VaultCommitInput(records: records, operationId: op, deviceId: "d", committedAtMs: 1, objects: objects)))
        }
        let none = await refused([])
        XCTAssertEqual(none?.isFormat, true)
        let twice = await refused([try entry("e9", title: "a"), try entry("e9", title: "b")])
        XCTAssertEqual(twice?.isFormat, true)
        let badOperation = await refused([try entry("e9", title: "a")], op: "op with spaces")
        XCTAssertEqual(badOperation?.isFormat, true)
        let badObject = await refused([try entry("e9", title: "a")], objects: [(key: "vault/current", bytes: Data())])
        XCTAssertEqual(badObject?.isFormat, true)
        let badRef = await refused([try entry("e9", title: "a", attachments: [VaultAttachment(role: "original", kind: "image", ref: "vault/current")])])
        XCTAssertEqual(badRef?.isFormat, true)

        let after = await store.writes
        XCTAssertEqual(after, before)
    }

    // MARK: - Deletion

    func testTombstoneIsNeverResurrectedWithoutUndelete() async throws {
        let store = InMemoryVaultObjectStore()
        var head = try await commit(store, try await newVault(store),
                                    [try entry("e1", title: "One"), try entry("e2", title: "Two")], op: "op-1")
        // Device B reads here, then goes offline.
        let offline = head
        head = try await commit(store, head, [.tombstone(id: "e1", itemType: "entry", deletedAtMs: 5, releasedRefs: [])], op: "op-2")
        XCTAssertNil(head.state.liveRecord(id: "e1"))
        XCTAssertEqual(head.state.counts, ["entry": 1, "tombstone": 1])

        // A writer on the current head may not write the item back.
        let writesBefore = await store.writes
        let refused = await vaultError(try await VaultStorage.commit(
            store: store, key: key, base: head,
            input: VaultCommitInput(records: [try entry("e1", title: "Back again")], operationId: "op-3", deviceId: "d", committedAtMs: 6)))
        XCTAssertEqual(refused, .tombstonedItem(id: "e1"))
        let writesAfter = await store.writes
        XCTAssertEqual(writesAfter, writesBefore)

        // The offline device's edit loses the pointer race and is not visible.
        let late = try await VaultStorage.commit(
            store: store, key: key, base: offline,
            input: VaultCommitInput(records: [try entry("e1", title: "Offline edit")], operationId: "op-b", deviceId: "b", committedAtMs: 6))
        guard case .conflict = late else { return XCTFail("Expected a conflict") }
        let afterLate = try await VaultStorage.read(store: store, key: key)
        XCTAssertNil(afterLate.state.liveRecord(id: "e1"))

        // Even a faulty writer's record in a later segment is ignored by every reader.
        var state = head.state
        var json = try entry("e1", title: "Faulty writer").json
        json["rev"] = 3
        try state.apply([try VaultRecord(validating: .object(json))])
        XCTAssertNil(state.liveRecord(id: "e1"))
        XCTAssertEqual(state.ignored, [VaultIgnoredRecord(id: "e1", rev: 3, type: "entry", reason: .tombstoned)])
        XCTAssertEqual(state.counts, ["entry": 1, "tombstone": 1])

        // An undelete at the tombstone's own revision is not enough; a later one is.
        var sameRev = head.state
        var undeleteJson = try entry("e1", title: "Restored", undelete: true).json
        undeleteJson["rev"] = 2
        try sameRev.apply([try VaultRecord(validating: .object(undeleteJson))])
        XCTAssertNil(sameRev.liveRecord(id: "e1"))

        head = try await commit(store, head, [try entry("e1", title: "Restored", undelete: true)], op: "op-4")
        XCTAssertEqual(head.state.liveRecord(id: "e1")?.rev, 3)
        XCTAssertEqual(head.state.counts, ["entry": 2])
        // After an accepted undelete the item is an ordinary item again.
        head = try await commit(store, head, [try entry("e1", title: "Edited after restore")], op: "op-5")
        XCTAssertEqual(try key.open(try XCTUnwrap(head.state.liveRecord(id: "e1")?.field("title"))), "Edited after restore")
        // A deleted item stays deleted across a checkpoint.
        head = try await commit(store, head, [.tombstone(id: "e2", itemType: "entry", deletedAtMs: 9)], op: "op-6")
        head = try await commit(store, head, [try entry("e7", title: "Seven")], op: "op-7", checkpoint: true)
        XCTAssertNil(head.state.liveRecord(id: "e2"))
        let again = await vaultError(try await VaultStorage.commit(
            store: store, key: key, base: head,
            input: VaultCommitInput(records: [try entry("e2", title: "Back")], operationId: "op-8", deviceId: "d", committedAtMs: 6)))
        XCTAssertEqual(again, .tombstonedItem(id: "e2"))
    }

    func testResolutionRules() throws {
        func record(_ json: VaultJSON) throws -> VaultRecord { try VaultRecord(validating: json) }
        func generic(_ id: String, rev: Int, type: String = "state") throws -> VaultRecord {
            try record(["t": .string(type), "id": .string(id), "rev": .int(rev), "createdAtMs": 1, "updatedAtMs": 1, "fields": [:], "meta": [:]])
        }
        var state = VaultState()
        try state.apply([try generic("a", rev: 3), try generic("a", rev: 2), try generic("a", rev: 3)])
        // A lower rev is ignored as stale; an equal rev later in the stream supersedes.
        XCTAssertEqual(state.ignored, [VaultIgnoredRecord(id: "a", rev: 2, type: "state", reason: .stale)])
        XCTAssertEqual(state.latest["a"]?.rev, 3)

        // A record may not change the type of an item, also through a tombstone.
        XCTAssertThrowsError(try state.apply([try generic("a", rev: 4, type: "memory")])) {
            XCTAssertEqual(($0 as? VaultError)?.isFormat, true)
        }
        XCTAssertThrowsError(try state.apply([
            try record(["t": "tombstone", "id": "a", "rev": 5, "itemType": "entry", "deletedAtMs": 1, "releasedRefs": []]),
        ]))
        // A later tombstone replaces an earlier one.
        try state.apply([
            try record(["t": "tombstone", "id": "a", "rev": 5, "itemType": "state", "deletedAtMs": 1, "releasedRefs": []]),
            try record(["t": "tombstone", "id": "a", "rev": 6, "itemType": "state", "deletedAtMs": 2, "releasedRefs": []]),
        ])
        XCTAssertEqual(state.tombstones.map(\.rev), [6])
        XCTAssertEqual(state.counts, ["tombstone": 1])
    }

    func testTombstonedConversationHidesItsBatchesAndChunkMap() async throws {
        let store = InMemoryVaultObjectStore()
        let messages = try (0..<3).map {
            VaultRecordDraft.message(id: "m\($0)", author: $0 % 2 == 0 ? "user" : "assistant", atMs: $0,
                                     text: try key.seal("Message \($0)", aad: "messages.text"))
        }
        var head = try await commit(store, try await newVault(store), [
            .conversation(id: "c1", createdAtMs: 1, updatedAtMs: 1, kind: "text",
                          fields: [("title", try key.seal("Talk", aad: "chats.title"))], batchCount: 1),
            .messages(conversationId: "c1", batch: 0, messages: messages),
            .chunkMap(conversationId: "c1", chunkerVersion: 1,
                      chunks: [VaultChunk(chunkIndex: 0, batch: 0, firstMessageId: "m0", lastMessageId: "m2")]),
            try entry("e1", title: "One"),
        ], op: "op-1")
        XCTAssertEqual(head.state.counts, ["conversation": 1, "messages": 1, "chunkmap": 1, "entry": 1])
        XCTAssertEqual(head.state.messages(conversationId: "c1").map(\.id), ["m0", "m1", "m2"])
        XCTAssertNotNil(head.state.chunkMap(conversationId: "c1"))

        head = try await commit(store, head, [.tombstone(id: "c1", itemType: "conversation", deletedAtMs: 2)], op: "op-2")
        XCTAssertEqual(head.state.counts, ["entry": 1, "tombstone": 1])
        XCTAssertTrue(head.state.conversations.isEmpty)
        XCTAssertTrue(head.state.messages(conversationId: "c1").isEmpty)
        XCTAssertNil(head.state.chunkMap(conversationId: "c1"))
        XCTAssertNil(head.state.liveRecord(id: "c1#000000"))
        XCTAssertEqual(head.state.liveRecords.map(\.id), ["e1"])
        // The batch record is still held, so an explicit undelete of the conversation shows it again.
        XCTAssertNotNil(head.state.latest["c1#000000"])
        head = try await commit(store, head, [
            .conversation(id: "c1", createdAtMs: 1, updatedAtMs: 3, kind: "text",
                          fields: [("title", try key.seal("Talk", aad: "chats.title"))], batchCount: 1, undelete: true),
        ], op: "op-3")
        XCTAssertEqual(head.state.messages(conversationId: "c1").count, 3)
    }

    // MARK: - Records

    func testUnknownRecordTypesAndMembersPassThroughUnchanged() async throws {
        let store = InMemoryVaultObjectStore()
        let future: VaultJSONObject = try XCTUnwrap(VaultJSON.parse(
            #"{"t":"future-kind","id":"f1","payload":{"z":1,"a":[true,null,1.5,"é\n"]},"n":12345678901234}"#).objectValue)
        var known = try entry("e1", title: "One").json
        known["futureMember"] = ["kept": true]
        var head = try await commit(store, try await newVault(store),
                                    [VaultRecordDraft(json: future), VaultRecordDraft(json: known)], op: "op-1")

        let held = try XCTUnwrap(head.state.liveRecord(id: "f1"))
        XCTAssertEqual(held.type, "future-kind")
        XCTAssertEqual(held.json["payload"], future["payload"])
        XCTAssertEqual(held.json["n"], .int(12_345_678_901_234))
        XCTAssertEqual(head.state.counts, ["future-kind": 1, "entry": 1])
        XCTAssertEqual(head.state.liveRecord(id: "e1")?.json["futureMember"], ["kept": true])

        // Through a checkpoint and a rewrite the unknown parts are still there, in stored order.
        head = try await commit(store, head, [VaultRecordDraft(rewriting: try XCTUnwrap(head.state.liveRecord(id: "e1")))],
                                op: "op-2", checkpoint: true)
        XCTAssertEqual(head.state.liveRecord(id: "f1")?.json.keys, ["t", "id", "payload", "n", "rev"])
        XCTAssertEqual(head.state.liveRecord(id: "f1")?.json["payload"]?.objectValue?.keys, ["z", "a"])
        XCTAssertEqual(head.state.liveRecord(id: "e1")?.json["futureMember"], ["kept": true])
        XCTAssertEqual(head.state.liveRecord(id: "e1")?.rev, 2)

        // The common rules still apply to unknown types.
        for bad in [#"{"t":"future-kind","rev":1}"#, #"{"t":"future-kind","id":"x","rev":0}"#,
                    #"{"t":"future-kind","id":"x","rev":1,"undelete":false}"#, #"{"id":"x","rev":1}"#, #"[1]"#] {
            XCTAssertThrowsError(try VaultRecord(validating: try VaultJSON.parse(bad)), bad)
        }
    }

    func testRefValidation() throws {
        for good in ["journals/e1/audio-1.m4a", "voice/call-1.wav", "vault/objects/ab/abcdef", "a", "vaults/x", "vault.json"] {
            XCTAssertTrue(VaultRecord.isValidRef(good), good)
        }
        for bad in ["", "/journals/e1", "journals//e1", "journals/./e1", "journals/../e1", "..", "a\\b", "a\u{0}b", "a\nb", "a\u{7F}b",
                    "vault", "vault/current", "vault/vault.json", "vault/manifests/000000000001-op", "vault/segments/ab/x",
                    "vault/checkpoints/x", "vault/objects", "journals/e1/", String(repeating: "a", count: 1025)] {
            XCTAssertFalse(VaultRecord.isValidRef(bad), bad)
        }

        func entryJSON(ref: String, thumbnail: VaultJSON = .null) -> VaultJSON {
            ["t": "entry", "id": "e", "rev": 1, "createdAtMs": 1, "updatedAtMs": 1, "entryType": "photo",
             "fields": [:], "prompts": [], "meta": [:], "links": [],
             "attachments": [["role": "original", "kind": "image", "ref": .string(ref), "cipher": "LLM1", "sha256": .null,
                              "thumbnailRef": thumbnail]]]
        }
        XCTAssertNoThrow(try VaultRecord(validating: entryJSON(ref: "journals/e/image.jpg", thumbnail: "vault/objects/ab/cd")))
        XCTAssertThrowsError(try VaultRecord(validating: entryJSON(ref: "vault/current")))
        XCTAssertThrowsError(try VaultRecord(validating: entryJSON(ref: "journals/e/image.jpg", thumbnail: "../x")))
        XCTAssertThrowsError(try VaultRecord(validating: [
            "t": "tombstone", "id": "e", "rev": 1, "itemType": "entry", "deletedAtMs": 1, "releasedRefs": ["vault/current"],
        ]))
        XCTAssertThrowsError(try VaultRecord(validating: [
            "t": "conversation", "id": "c", "rev": 1, "createdAtMs": 1, "updatedAtMs": 1, "kind": "text", "fields": [:],
            "batchCount": 0, "sessions": [["sessionId": "s", "recording": ["ref": "vault/vault.json", "cipher": "LLM1"]]],
        ]))
    }

    func testJSONFormsMatchTheReference() throws {
        // Compact form, member order kept, the escapes JSON.stringify writes.
        let value: VaultJSON = ["b": 1, "a": ["x", .null, true, 1.5, 61.2, 3.0], "s": "q\"\\\n\t\u{1}\u{e9}/", "o": [:], "e": []]
        XCTAssertEqual(value.encodedString(), #"{"b":1,"a":["x",null,true,1.5,61.2,3],"s":"q\"\\\n\t\u0001é/","o":{},"e":[]}"#)
        XCTAssertEqual(try VaultJSON.parse(value.encodedString()), value)
        // Header and pointer form: two-space indent and a final newline.
        let pretty: VaultJSON = ["format": "argo-vault", "n": 1, "o": ["k": []]]
        XCTAssertEqual(String(decoding: pretty.encodedPrettyData(), as: UTF8.self),
                       "{\n  \"format\": \"argo-vault\",\n  \"n\": 1,\n  \"o\": {\n    \"k\": []\n  }\n}\n")
        // Stored envelope objects use the reference member order.
        let envelope = try key.sealEnvelope("x", aad: "a")
        XCTAssertTrue(String(decoding: VaultEnvelope.objectBytes(envelope), as: UTF8.self).hasPrefix(#"{"v":1,"alg":"A256GCM","iv":""#))
        XCTAssertEqual(VaultRecord.messagesBatchId(conversationId: "c", batch: 12), "c#000012")
        XCTAssertEqual(VaultFormat.manifestAad(vaultId: "v", revision: 42), "vault.v1.manifest|v|42")
        XCTAssertEqual(VaultFormat.segmentAad(vaultId: "v", segmentKey: "vault/segments/ab/x"), "vault.v1.segment|v|vault/segments/ab/x")
        XCTAssertEqual(VaultFormat.pad12(42), "000000000042")

        for bad in ["{\"a\":1,}", "[1 2]", "01", "{'a':1}", "\"\u{1}\"", "1 2", "", "nul", "{\"a\":1}x", "\u{FEFF}{}"] {
            XCTAssertThrowsError(try VaultJSON.parse(bad), bad)
        }
        XCTAssertThrowsError(try VaultJSON.parse(Data([0x22, 0xFF, 0x22])))
        XCTAssertEqual(try VaultJSON.parse(#""😀é""#), .string("\u{1F600}\u{e9}"))
        XCTAssertEqual(try VaultJSON.parse("1.0").safeInt, 1)
        XCTAssertNil(try VaultJSON.parse("9007199254740993").safeInt)
    }

    // MARK: - Cross-check with the reference reader

    /// Writes a vault with several commits to a directory. When the environment
    /// names `VAULT_CROSSCHECK_DIR` the vault is left there for the TypeScript
    /// reference reader (`argo-vault-read verify`); otherwise a temporary
    /// directory is used and removed.
    func testWritesAVaultTheReferenceReaderCanVerify() async throws {
        let requested = ProcessInfo.processInfo.environment["VAULT_CROSSCHECK_DIR"]
        let root = requested.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("vault-cross-" + UUID().uuidString)
        try? FileManager.default.removeItem(at: root)
        defer { if requested == nil { try? FileManager.default.removeItem(at: root) } }

        let fixtureKey = try VaultFixtures.key()
        let code = try VaultFixtures.recoveryCode()
        let store = DirectoryVaultObjectStore(root: root)
        func write(_ base: VaultSnapshot, _ records: [VaultRecordDraft], op: String,
                   objects: [(key: String, bytes: Data)] = [], checkpoint: Bool? = nil) async throws -> VaultSnapshot {
            let result = try await VaultStorage.commit(
                store: store, key: fixtureKey, base: base,
                input: VaultCommitInput(records: records, operationId: op, deviceId: "ios-test",
                                        committedAtMs: 1_765_800_000_000 + base.revision, objects: objects, checkpoint: checkpoint))
            guard case .committed(_, let snapshot) = result else { throw VaultError.storage("conflict") }
            return snapshot
        }
        func seal(_ text: String, _ aad: String) throws -> VaultSealedField { try fixtureKey.seal(text, aad: aad) }

        var head = try await VaultStorage.createVault(
            store: store, key: fixtureKey, createdAtMs: 1_765_800_000_000,
            keySlots: [VaultFormat.recoverySlot: VaultCodec.wrapForRecoveryCode(key: fixtureKey, recoveryCode: code)])

        // Media in three chunks with a recorded hash, and one object without a hash.
        let photo = try VaultMedia.encrypt(Data((0..<5000).map { UInt8($0 % 251) }), key: fixtureKey, chunkSize: 2048)
        let photoKey = VaultFormat.newObjectKey()
        let audio = try VaultMedia.encrypt(Data("not really audio".utf8), key: fixtureKey)
        let audioKey = "journals/entry-voice/audio-ios.m4a"

        head = try await write(head, [
            .entry(id: "entry-text", createdAtMs: 1_765_700_000_000, updatedAtMs: 1_765_700_000_000, entryType: "text",
                   fields: [("title", try seal("Written on iOS", "journals.title")),
                            ("content", try seal("Line one.\nLine two with \"quotes\" and caf\u{e9} \u{1F600}.", "journals.content"))],
                   prompts: [try seal("What went well?", "journals.prompts.items.0")], wordCount: 9),
            .entry(id: "entry-photo", createdAtMs: 1_765_710_000_000, updatedAtMs: 1_765_710_000_000, entryType: "photo",
                   fields: [("title", try seal("Photo", "journals.title"))],
                   attachments: [VaultAttachment(role: "original", kind: "image", ref: photoKey,
                                                 sha256: VaultHash.sha256Hex(photo), bytes: photo.count, width: 4, height: 3)]),
            .entry(id: "entry-voice", createdAtMs: 1_765_720_000_000, updatedAtMs: 1_765_720_000_000, entryType: "voice",
                   fields: [("title", try seal("Voice", "journals.title")), ("content", try seal("Transcript.", "journals.content"))],
                   attachments: [VaultAttachment(role: "original", kind: "audio", ref: audioKey, durationSec: 61.2)]),
            .generic(type: "profile", id: "profile", createdAtMs: 1, updatedAtMs: 1,
                     fields: [("biography", try seal("Test person.", "users.biography"))]),
        ], op: "op-0001", objects: [(key: photoKey, bytes: photo), (key: audioKey, bytes: audio)])

        let messages = try (0..<4).map {
            VaultRecordDraft.message(id: "msg-\($0)", author: $0 % 2 == 0 ? "user" : "assistant", atMs: 1_765_730_000_000 + $0,
                                     text: try seal("Message \($0)", "messages.text"), agentId: $0 % 2 == 0 ? nil : "mirror")
        }
        head = try await write(head, [
            .conversation(id: "conv-1", createdAtMs: 1_765_730_000_000, updatedAtMs: 1_765_730_000_003, kind: "text",
                          fields: [("title", try seal("A talk", "chats.title"))], batchCount: 1),
            .messages(conversationId: "conv-1", batch: 0, messages: messages),
            .chunkMap(conversationId: "conv-1", chunkerVersion: 1,
                      chunks: [VaultChunk(chunkIndex: 0, batch: 0, firstMessageId: "msg-0", lastMessageId: "msg-3")]),
            VaultRecordDraft(json: ["t": "future-kind", "id": "future-1", "payload": ["kept": true]]),
        ], op: "op-0002")

        head = try await write(head, [.tombstone(id: "entry-text", itemType: "entry", deletedAtMs: 1_765_740_000_000)], op: "op-0003")
        head = try await write(head, [
            .entry(id: "entry-text", createdAtMs: 1_765_700_000_000, updatedAtMs: 1_765_750_000_000, entryType: "text",
                   fields: [("title", try seal("Written on iOS, restored", "journals.title")),
                            ("content", try seal("Restored by an explicit undelete.", "journals.content"))], undelete: true),
            .tombstone(id: "entry-voice", itemType: "entry", deletedAtMs: 1_765_750_000_000, releasedRefs: [audioKey]),
        ], op: "op-0004", checkpoint: true)
        head = try await write(head, [
            .generic(type: "report", id: "report:daily:2025-12-15", createdAtMs: 2, updatedAtMs: 2, kind: "daily",
                     fields: [("insights", try seal("Two entries.", "dailyReports.insights"))],
                     meta: VaultJSONObject([("date", "2025-12-15")])),
        ], op: "op-0005")

        // Read it back the way a restore would: recovery code only.
        let reader = DirectoryVaultObjectStore(root: root, readOnly: true)
        let unlocked = try VaultCodec.unlock(header: try await VaultStorage.readHeader(store: reader), recoveryCode: code)
        let snapshot = try await VaultStorage.read(store: reader, key: unlocked)
        XCTAssertEqual(snapshot, head)
        XCTAssertEqual(snapshot.revision, 5)
        XCTAssertEqual(snapshot.manifest?.checkpoint?.revision, 3)
        XCTAssertEqual(snapshot.manifest?.segments.map(\.firstRevision), [4, 5])
        XCTAssertEqual(snapshot.state.counts, ["entry": 2, "profile": 1, "conversation": 1, "messages": 1, "chunkmap": 1,
                                               "future-kind": 1, "report": 1, "tombstone": 1])
        XCTAssertEqual(snapshot.state.entries.map(\.id), ["entry-photo", "entry-text"])
        XCTAssertEqual(try unlocked.open(try XCTUnwrap(snapshot.state.liveRecord(id: "entry-text")?.field("title"))),
                       "Written on iOS, restored")
        XCTAssertEqual(snapshot.state.mediaRefs.map(\.ref), [photoKey])
        let storedPhoto = try await reader.get(photoKey)
        XCTAssertEqual(try VaultMedia.decrypt(try XCTUnwrap(storedPhoto?.bytes), key: unlocked), Data((0..<5000).map { UInt8($0 % 251) }))
        if let requested { print("VAULT_CROSSCHECK wrote revision \(snapshot.revision) to \(requested)") }
    }
}
