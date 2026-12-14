import XCTest
@testable import LuminaLog

/// Reads the shared format fixtures and compares the result with
/// `expected.json`, the plaintext the TypeScript reference generated them from.
final class VaultFixtureTests: XCTestCase {

    private func readMain() async throws -> (VaultSnapshot, VaultKey, InMemoryVaultObjectStore) {
        let store = try await VaultFixtures.memoryStore("main")
        let key = try VaultFixtures.key()
        return (try await VaultStorage.read(store: store, key: key), key, store)
    }

    private func openFields(_ record: VaultRecord, _ key: VaultKey) throws -> VaultJSON {
        .object(VaultJSONObject(try record.fields.map { ($0.name, .string(try key.open($0.field))) }))
    }

    private func strings(_ json: VaultJSON?) -> [String] {
        (json?.arrayValue ?? []).compactMap(\.stringValue)
    }

    // MARK: - Unlock

    func testRecoveryCodeUnlocksTheFixtureKey() async throws {
        let header = try await VaultStorage.readHeader(store: try VaultFixtures.directoryStore("main"))
        let unlocked = try VaultCodec.unlock(header: header, recoveryCode: try VaultFixtures.recoveryCode())
        XCTAssertEqual(unlocked.symmetricKey.rawData, try VaultFixtures.key().symmetricKey.rawData)

        // A typed variant of the same code normalizes to the same key.
        let typed = try VaultFixtures.recoveryCode().lowercased().replacingOccurrences(of: "-", with: " ")
        XCTAssertEqual(try VaultCodec.unlock(header: header, recoveryCode: typed).symmetricKey.rawData, unlocked.symmetricKey.rawData)
    }

    func testWrongRecoveryCodeAndWrongKeyAreKeyErrors() async throws {
        let store = try VaultFixtures.directoryStore("main")
        let header = try await VaultStorage.readHeader(store: store)
        XCTAssertThrowsError(try VaultCodec.unlock(header: header, recoveryCode: "ZZZZ-ZZZZ-ZZZZ")) {
            XCTAssertEqual(($0 as? VaultError)?.isKey, true)
        }
        let wrongKey = try VaultKey(rawBytes: Data(repeating: 9, count: 32))
        let error = await vaultError(try await VaultStorage.read(store: store, key: wrongKey))
        XCTAssertEqual(error?.isKey, true)
    }

    func testReadsThroughTheDirectoryStoreAfterRecoveryUnlock() async throws {
        let store = try VaultFixtures.directoryStore("main")
        let header = try await VaultStorage.readHeader(store: store)
        let key = try VaultCodec.unlock(header: header, recoveryCode: try VaultFixtures.recoveryCode())
        let snapshot = try await VaultStorage.read(store: store, key: key)
        XCTAssertEqual(snapshot.revision, 5)
        XCTAssertEqual(snapshot.state.entries.count, 7)
    }

    // MARK: - main against expected.json

    func testVaultSummaryMatchesExpected() async throws {
        let expected = try XCTUnwrap(try VaultFixtures.json("expected.json")["vault"])
        let (snapshot, _, _) = try await readMain()
        XCTAssertEqual(snapshot.header.vaultId, expected["vaultId"]?.stringValue)
        XCTAssertEqual(snapshot.header.formatVersion, expected["formatVersion"]?.safeInt)
        XCTAssertEqual(snapshot.manifest?.formatVersion, expected["formatVersion"]?.safeInt)
        XCTAssertEqual(snapshot.storageGeneration, expected["storageGeneration"]?.safeInt)
        XCTAssertEqual(snapshot.revision, expected["revision"]?.safeInt)
        XCTAssertFalse(snapshot.readOnly)
        XCTAssertEqual(snapshot.manifest?.checkpoint?.revision, expected["checkpointRevision"]?.safeInt)
        XCTAssertEqual(snapshot.manifest?.segments.map(\.firstRevision),
                       expected["listedSegmentRevisions"]?.arrayValue?.compactMap(\.safeInt))
        XCTAssertEqual(snapshot.pointer?.manifestSha256, expected["manifestSha256"]?.stringValue)

        var counts: [String: Int] = [:]
        for pair in expected["counts"]?.objectValue?.pairs ?? [] { counts[pair.key] = pair.value.safeInt }
        XCTAssertEqual(snapshot.state.counts, counts)
        XCTAssertEqual(snapshot.manifest?.counts, counts)
    }

    func testEntriesMatchExpectedInOrder() async throws {
        let expected = try XCTUnwrap(try VaultFixtures.json("expected.json")["entriesNewestFirst"]?.arrayValue)
        let (snapshot, key, _) = try await readMain()
        let entries = snapshot.state.entries
        XCTAssertEqual(entries.map(\.id), expected.compactMap { $0["id"]?.stringValue })
        XCTAssertEqual(entries.count, 7)
        for (entry, want) in zip(entries, expected) {
            XCTAssertEqual(entry.rev, want["rev"]?.safeInt, entry.id)
            XCTAssertEqual(entry.entryType, want["entryType"]?.stringValue, entry.id)
            XCTAssertEqual(entry.createdAtMs, want["createdAtMs"]?.safeInt, entry.id)
            XCTAssertEqual(entry.updatedAtMs, want["updatedAtMs"]?.safeInt, entry.id)
            XCTAssertEqual(try openFields(entry, key), want["fields"], entry.id)
            XCTAssertEqual(try entry.prompts.map { try key.open($0) }, strings(want["prompts"]), entry.id)
            XCTAssertEqual(VaultState.mediaRefs(of: entry).map(\.ref), strings(want["attachmentRefs"]), entry.id)
            let links: [VaultJSON] = entry.links.map { $0.json }
            XCTAssertEqual(VaultJSON.array(links), want["links"], entry.id)
        }
    }

    func testConversationMatchesExpectedInOrder() async throws {
        let expected = try XCTUnwrap(try VaultFixtures.json("expected.json")["conversations"]?.arrayValue)
        let (snapshot, key, _) = try await readMain()
        let conversations = snapshot.state.conversations
        XCTAssertEqual(conversations.map(\.id), expected.compactMap { $0["id"]?.stringValue })
        for (conversation, want) in zip(conversations, expected) {
            XCTAssertEqual(conversation.rev, want["rev"]?.safeInt)
            XCTAssertEqual(conversation.kind, want["kind"]?.stringValue)
            XCTAssertEqual(try openFields(conversation, key), want["fields"])
            XCTAssertEqual(conversation.batchCount, want["batchCount"]?.safeInt)

            let batchSizes = (0..<(conversation.batchCount ?? 0)).map { batch in
                snapshot.state.liveRecord(id: VaultRecord.messagesBatchId(conversationId: conversation.id, batch: batch))?
                    .messages.count ?? -1
            }
            XCTAssertEqual(batchSizes, want["batchSizes"]?.arrayValue?.compactMap(\.safeInt))

            let sessions: [VaultJSON] = conversation.sessions.map {
                ["sessionId": .string($0.sessionId), "mode": VaultJSON(optional: $0.mode),
                 "recordingRef": VaultJSON(optional: $0.recordingRef)]
            }
            XCTAssertEqual(VaultJSON.array(sessions), want["sessions"])

            let messages = snapshot.state.messages(conversationId: conversation.id)
            let wantMessages = try XCTUnwrap(want["messagesInOrder"]?.arrayValue)
            XCTAssertEqual(messages.count, 55)
            XCTAssertEqual(messages.map(\.id), wantMessages.compactMap { $0["id"]?.stringValue })
            for (message, wantMessage) in zip(messages, wantMessages) {
                let sources: [VaultJSON] = try message.sources.map {
                    ["journalId": VaultJSON(optional: $0.journalId),
                     "snippet": VaultJSON(optional: try $0.snippet.map { try key.open($0) }),
                     "title": VaultJSON(optional: try $0.title.map { try key.open($0) })]
                }
                let plain: VaultJSON = [
                    "id": .string(message.id), "author": .string(message.author),
                    "agentId": VaultJSON(optional: message.agentId), "atMs": .int(message.atMs),
                    "inputMode": VaultJSON(optional: message.inputMode), "sessionId": VaultJSON(optional: message.sessionId),
                    "text": .string(try key.open(try XCTUnwrap(message.text))), "sources": .array(sources),
                ]
                XCTAssertEqual(plain, wantMessage, message.id)
            }

            let chunks: [VaultJSON] = (snapshot.state.chunkMap(conversationId: conversation.id)?.chunks ?? []).map {
                ["chunkIndex": .int($0.chunkIndex), "batch": .int($0.batch),
                 "firstMessageId": .string($0.firstMessageId), "lastMessageId": .string($0.lastMessageId)]
            }
            XCTAssertEqual(VaultJSON.array(chunks), want["chunkMap"])
        }
    }

    func testOtherRecordsMatchExpected() async throws {
        let expected = try XCTUnwrap(try VaultFixtures.json("expected.json")["otherRecords"]?.arrayValue)
        let (snapshot, key, _) = try await readMain()
        XCTAssertEqual(expected.count, 8)
        let generic = snapshot.state.liveRecords.filter { VaultRecordType.generic.contains($0.type) }
        XCTAssertEqual(Set(generic.map(\.id)), Set(expected.compactMap { $0["id"]?.stringValue }))
        for want in expected {
            let id = try XCTUnwrap(want["id"]?.stringValue)
            let record = try XCTUnwrap(snapshot.state.liveRecord(id: id), id)
            XCTAssertEqual(record.type, want["t"]?.stringValue, id)
            if let kind = want["kind"] { XCTAssertEqual(VaultJSON(optional: record.kind), kind, id) }
            XCTAssertEqual(try openFields(record, key), want["fields"], id)
            let lists = VaultJSON.object(VaultJSONObject(try record.lists.map { list in
                (list.name, .array(try list.items.map { .string(try key.open($0)) }))
            }))
            XCTAssertEqual(lists, want["lists"], id)
        }
    }

    func testDeletionsUndeleteAndConflictSiblingMatchExpected() async throws {
        let expected = try VaultFixtures.json("expected.json")
        let (snapshot, _, _) = try await readMain()

        let tombstones: [VaultJSON] = snapshot.state.tombstones.map {
            ["id": .string($0.id), "itemType": .string($0.itemType), "rev": .int($0.rev)]
        }
        XCTAssertEqual(VaultJSON.array(tombstones), expected["tombstones"])

        // The write over the deletion in revision 5 is ignored, never applied.
        let ignored: [VaultJSON] = snapshot.state.ignored.map {
            ["id": .string($0.id), "rev": .int($0.rev), "t": .string($0.type), "reason": .string($0.reason.rawValue)]
        }
        XCTAssertEqual(VaultJSON.array(ignored), expected["ignoredRecords"])
        XCTAssertNil(snapshot.state.liveRecord(id: "entry-deleted"))
        XCTAssertFalse(snapshot.state.entries.contains { $0.id == "entry-deleted" })

        for want in expected["undeleted"]?.arrayValue ?? [] {
            let record = try XCTUnwrap(snapshot.state.liveRecord(id: try XCTUnwrap(want["id"]?.stringValue)))
            XCTAssertEqual(record.rev, want["restoredAtRev"]?.safeInt)
            XCTAssertTrue(record.undelete)
        }
        XCTAssertEqual(expected["undeleted"]?.arrayValue?.count, 1)

        for want in expected["conflictSiblings"]?.arrayValue ?? [] {
            let record = try XCTUnwrap(snapshot.state.liveRecord(id: try XCTUnwrap(want["id"]?.stringValue)))
            XCTAssertEqual(record.links, [VaultItemLink(rel: VaultItemLink.conflictOf, id: try XCTUnwrap(want["conflictOf"]?.stringValue))])
        }
        XCTAssertEqual(expected["conflictSiblings"]?.arrayValue?.count, 1)
    }

    func testMediaMatchesExpected() async throws {
        let expected = try VaultFixtures.json("expected.json")
        let wantMedia = try XCTUnwrap(expected["media"]?.arrayValue)
        let (snapshot, key, store) = try await readMain()
        let refs = snapshot.state.mediaRefs
        XCTAssertEqual(Set(refs.map(\.ref)), Set(wantMedia.compactMap { $0["ref"]?.stringValue }))
        XCTAssertEqual(wantMedia.count, 7)
        for want in wantMedia {
            let ref = try XCTUnwrap(want["ref"]?.stringValue)
            let media = try XCTUnwrap(refs.first { $0.ref == ref }, ref)
            XCTAssertEqual(VaultJSON(optional: media.sha256), want["recordedSha256"], ref)
            let object = try await store.get(ref)
            let stored = try XCTUnwrap(object?.bytes, ref)
            XCTAssertEqual(stored.count, want["storedBytes"]?.safeInt, ref)
            XCTAssertEqual(VaultHash.sha256Hex(stored), want["storedSha256"]?.stringValue, ref)
            let chunkSize = stored.subdata(in: 4..<8).reduce(0) { $0 << 8 | Int($1) }
            XCTAssertEqual(chunkSize, want["chunkSize"]?.safeInt, ref)
            let plaintext = try VaultMedia.decrypt(stored, key: key)
            XCTAssertEqual(plaintext.count, want["plaintextBytes"]?.safeInt, ref)
            XCTAssertEqual(VaultHash.sha256Hex(plaintext), want["plaintextSha256"]?.stringValue, ref)
        }
        XCTAssertEqual(refs.filter { $0.sha256 == nil }.map(\.ref), strings(expected["legacy"]?["unhashedRefs"]))
    }

    // MARK: - format-v2

    func testFormatVersion2OpensReadOnlyAndRefusesCommitBeforeAnyWrite() async throws {
        let expected = try XCTUnwrap(try VaultFixtures.json("expected.json")["formatVersion2"])
        let store = try await VaultFixtures.memoryStore("format-v2")
        let header = try await VaultStorage.readHeader(store: store)
        let key = try VaultCodec.unlock(header: header, recoveryCode: try VaultFixtures.recoveryCode())
        let snapshot = try await VaultStorage.read(store: store, key: key)

        XCTAssertTrue(snapshot.readOnly)
        XCTAssertEqual(snapshot.header.formatVersion, expected["formatVersion"]?.safeInt)
        XCTAssertEqual(snapshot.header.vaultId, expected["vaultId"]?.stringValue)
        XCTAssertEqual(snapshot.revision, expected["revision"]?.safeInt)
        let wantEntries = try XCTUnwrap(expected["entries"]?.arrayValue)
        XCTAssertEqual(snapshot.state.entries.map(\.id), wantEntries.compactMap { $0["id"]?.stringValue })
        for (entry, want) in zip(snapshot.state.entries, wantEntries) {
            XCTAssertEqual(try openFields(entry, key), want["fields"])
        }

        let before = try await VaultFixtures.objects("format-v2")
        let draft = VaultRecordDraft.entry(
            id: "entry-new", createdAtMs: 1, updatedAtMs: 1, entryType: "text",
            fields: [("title", try key.seal("No", aad: "journals.title"))])
        let error = await vaultError(try await VaultStorage.commit(
            store: store, key: key, base: snapshot,
            input: VaultCommitInput(records: [draft], operationId: "op-refused", deviceId: "test", committedAtMs: 1)))
        XCTAssertEqual(error, .unsupportedFormatVersion(
            message: "This vault uses format version 2; this version writes only version 1", formatVersion: 2))
        let writes = await store.writes
        XCTAssertEqual(writes, 0)
        for (objectKey, bytes) in before {
            let now = try await store.get(objectKey)?.bytes
            XCTAssertEqual(now, bytes, objectKey)
        }
        let keys = try await store.list(prefix: "")
        XCTAssertEqual(keys.count, before.count)
    }

    func testFormatVersion2ThatDoesNotFollowVersion1RulesIsRefused() async throws {
        // Make the pointer disagree with the header: a newer format this codec cannot follow.
        var objects = try await VaultFixtures.objects("format-v2")
        let pointer = try XCTUnwrap(objects[VaultFormat.pointerKey])
        let text = try XCTUnwrap(String(data: pointer, encoding: .utf8))
        objects[VaultFormat.pointerKey] = Data(text.replacingOccurrences(of: "\"formatVersion\": 2", with: "\"formatVersion\": 3").utf8)
        XCTAssertNotEqual(objects[VaultFormat.pointerKey], pointer)
        let error = await vaultError(try await VaultStorage.read(
            store: InMemoryVaultObjectStore(objects: objects), key: try VaultFixtures.key()))
        XCTAssertEqual(error?.isUnsupportedVersion, true)
    }

    // MARK: - Tampering

    /// Reads `main` with one object replaced and returns the error.
    private func readTampered(_ objects: [String: Data], _ key: String, _ bytes: Data) async throws -> VaultError? {
        var copy = objects
        copy[key] = bytes
        do {
            _ = try await VaultStorage.read(store: InMemoryVaultObjectStore(objects: copy), key: try VaultFixtures.key())
            return nil
        } catch let error as VaultError {
            return error
        }
    }

    /// Flips one bit at positions spread across the object; every variant must fail the read.
    private func assertEveryFlipFails(_ objectKey: String, objects: [String: Data], file: StaticString = #filePath, line: UInt = #line) async throws {
        let original = try XCTUnwrap(objects[objectKey], objectKey, file: file, line: line)
        let step = max(1, original.count / 48)
        var tried = 0
        for position in Array(stride(from: 0, to: original.count, by: step)) + [original.count - 1] {
            var bytes = original
            bytes[bytes.startIndex + position] ^= 0x01
            let error = try await readTampered(objects, objectKey, bytes)
            XCTAssertNotNil(error, "\(objectKey) byte \(position) changed and the vault still read", file: file, line: line)
            tried += 1
        }
        XCTAssertGreaterThan(tried, 40, file: file, line: line)
    }

    func testTamperedPointerFails() async throws {
        let objects = try await VaultFixtures.objects("main")
        let original = try XCTUnwrap(objects[VaultFormat.pointerKey])
        let text = try XCTUnwrap(String(data: original, encoding: .utf8))
        let pointer = try XCTUnwrap(try VaultJSON.parse(original).objectValue)
        let sha = try XCTUnwrap(pointer["manifestSha256"]?.stringValue)
        let seal = try XCTUnwrap(pointer["seal"])
        let edits: [(String, String, String)] = [
            ("revision", "\"revision\": 5", "\"revision\": 4"),
            ("revision up", "\"revision\": 5", "\"revision\": 6"),
            ("storageGeneration", "\"storageGeneration\": 1", "\"storageGeneration\": 2"),
            ("formatVersion", "\"formatVersion\": 1", "\"formatVersion\": 2"),
            ("vaultId", "0f6c9a0e", "0f6c9a0f"),
            ("manifestSha256", sha, String(sha.dropLast()) + (sha.hasSuffix("0") ? "1" : "0")),
            ("manifestKey", "000000000005-op-0005", "000000000004-op-0004"),
            ("seal ct", try XCTUnwrap(seal["ct"]?.stringValue), "A" + String(try XCTUnwrap(seal["ct"]?.stringValue).dropFirst())),
            ("seal tag", try XCTUnwrap(seal["tag"]?.stringValue), "B" + String(try XCTUnwrap(seal["tag"]?.stringValue).dropFirst())),
            ("seal iv", try XCTUnwrap(seal["iv"]?.stringValue), "C" + String(try XCTUnwrap(seal["iv"]?.stringValue).dropFirst())),
        ]
        for (name, from, to) in edits {
            let changed = text.replacingOccurrences(of: from, with: to)
            XCTAssertNotEqual(changed, text, name)
            let error = try await readTampered(objects, VaultFormat.pointerKey, Data(changed.utf8))
            XCTAssertNotNil(error, "pointer edit \(name) was accepted")
        }
        // A sealed member changed without the key is an integrity failure.
        let rolled = try await readTampered(
            objects, VaultFormat.pointerKey, Data(text.replacingOccurrences(of: "\"revision\": 5", with: "\"revision\": 4").utf8))
        XCTAssertEqual(rolled?.isIntegrity, true)
        try await assertEveryFlipFails(VaultFormat.pointerKey, objects: objects)
    }

    func testTamperedManifestFails() async throws {
        let objects = try await VaultFixtures.objects("main")
        let (snapshot, _, _) = try await readMain()
        let manifestKey = try XCTUnwrap(snapshot.pointer?.manifestKey)
        try await assertEveryFlipFails(manifestKey, objects: objects)
        var bytes = try XCTUnwrap(objects[manifestKey])
        bytes[bytes.startIndex + bytes.count / 2] ^= 0x01
        let error = try await readTampered(objects, manifestKey, bytes)
        XCTAssertEqual(error?.isIntegrity, true)

        // An older genuine manifest in the head's place fails too.
        let older = try XCTUnwrap(objects["vault/manifests/000000000004-op-0004"])
        let swapped = try await readTampered(objects, manifestKey, older)
        XCTAssertEqual(swapped?.isIntegrity, true)
    }

    func testTamperedSegmentFails() async throws {
        let objects = try await VaultFixtures.objects("main")
        let (snapshot, _, _) = try await readMain()
        let segments = try XCTUnwrap(snapshot.manifest?.segments)
        XCTAssertEqual(segments.count, 2)
        for segment in segments {
            try await assertEveryFlipFails(segment.key, objects: objects)
        }
        // One listed segment standing in for the other fails: each is bound to its own key.
        let swapped = try await readTampered(objects, segments[0].key, try XCTUnwrap(objects[segments[1].key]))
        XCTAssertEqual(swapped?.isIntegrity, true)
        // A missing segment fails the whole read.
        var missing = objects
        missing[segments[1].key] = nil
        let error = await vaultError(try await VaultStorage.read(
            store: InMemoryVaultObjectStore(objects: missing), key: try VaultFixtures.key()))
        XCTAssertEqual(error, .missingObject(key: segments[1].key))
    }

    func testTamperedCheckpointFails() async throws {
        let objects = try await VaultFixtures.objects("main")
        let (snapshot, _, _) = try await readMain()
        let checkpoint = try XCTUnwrap(snapshot.manifest?.checkpoint)
        try await assertEveryFlipFails(checkpoint.key, objects: objects)
        // Removing bytes from the end (a truncated container) fails on the recorded hash.
        let original = try XCTUnwrap(objects[checkpoint.key])
        let truncated = try await readTampered(objects, checkpoint.key, original.prefix(original.count - 40))
        XCTAssertEqual(truncated?.isIntegrity, true)
    }

    func testSealedObjectsOpenOnlyUnderTheirOwnContext() async throws {
        let objects = try await VaultFixtures.objects("main")
        let key = try VaultFixtures.key()
        let (snapshot, _, _) = try await readMain()
        let manifest = try XCTUnwrap(snapshot.manifest)
        let pointer = try XCTUnwrap(snapshot.pointer)
        let bytes = try XCTUnwrap(objects[pointer.manifestKey])
        // The right bytes and hash, claimed for another revision or another vault.
        XCTAssertThrowsError(try VaultCodec.openManifest(
            key: key, bytes: bytes, vaultId: manifest.vaultId, revision: 4, sha256: pointer.manifestSha256, formatVersion: 1))
        XCTAssertThrowsError(try VaultCodec.openManifest(
            key: key, bytes: bytes, vaultId: "another-vault", revision: 5, sha256: pointer.manifestSha256, formatVersion: 1))
        // The authenticated formatVersion must agree with the header's.
        XCTAssertThrowsError(try VaultCodec.openManifest(
            key: key, bytes: bytes, vaultId: manifest.vaultId, revision: 5, sha256: pointer.manifestSha256, formatVersion: 2)) {
            XCTAssertEqual(($0 as? VaultError)?.isIntegrity, true)
        }
        XCTAssertNoThrow(try VaultCodec.openManifest(
            key: key, bytes: bytes, vaultId: manifest.vaultId, revision: 5, sha256: pointer.manifestSha256, formatVersion: 1,
            storageGeneration: 1))
    }

    func testHeaderWithUnknownCiphersOrRecoveryParametersIsRefused() async throws {
        let objects = try await VaultFixtures.objects("main")
        let text = try XCTUnwrap(String(data: try XCTUnwrap(objects[VaultFormat.headerKey]), encoding: .utf8))
        for (from, to) in [("A256GCM-envelope-v1", "A128GCM-envelope-v1"), ("luminalog-recovery-kek-salt-v1", "other-salt"),
                           ("\"LLM1\"", "\"LLM2\""), ("argo-vault", "argo-vaults")] {
            let changed = text.replacingOccurrences(of: from, with: to)
            XCTAssertNotEqual(changed, text)
            XCTAssertThrowsError(try VaultCodec.parseHeader(Data(changed.utf8)), from) {
                XCTAssertEqual(($0 as? VaultError)?.isFormat, true)
            }
        }
    }

    // MARK: - Rollback

    func testRollbackIsDetectedWithALastSeenRevision() async throws {
        let (snapshot, key, store) = try await readMain()
        let seen = snapshot.lastSeen
        XCTAssertEqual(seen, VaultLastSeen(revision: 5, storageGeneration: 1, manifestSha256: snapshot.pointer?.manifestSha256))

        // The same head again is fine.
        let again = try await VaultStorage.read(store: store, key: key, lastSeen: seen)
        XCTAssertEqual(again.revision, 5)

        // A client that saw revision 6 refuses this vault.
        let newer = await vaultError(try await VaultStorage.read(store: store, key: key, lastSeen: VaultLastSeen(revision: 6)))
        XCTAssertEqual(newer, .rollback(
            message: "The pointer names revision 5, older than revision 6 seen before", seenRevision: 6, foundRevision: 5))

        // The same revision with another manifest hash is refused.
        let other = VaultLastSeen(revision: 5, storageGeneration: 1, manifestSha256: String(repeating: "0", count: 64))
        let forked = await vaultError(try await VaultStorage.read(store: store, key: key, lastSeen: other))
        XCTAssertEqual(forked?.isRollback, true)

        // A newer storage generation was seen.
        let moved = await vaultError(try await VaultStorage.read(
            store: store, key: key, lastSeen: VaultLastSeen(revision: 1, storageGeneration: 2)))
        XCTAssertEqual(moved?.isRollback, true)

        // The pointer disappeared after a commit was seen.
        await store.remove(VaultFormat.pointerKey)
        let gone = await vaultError(try await VaultStorage.read(store: store, key: key, lastSeen: seen))
        XCTAssertEqual(gone, .rollback(
            message: "The pointer is gone but a committed revision was seen before", seenRevision: 5, foundRevision: 0))
        // Without memory the same store reads as an empty vault.
        let empty = try await VaultStorage.read(store: store, key: key)
        XCTAssertEqual(empty.revision, 0)
    }
}
