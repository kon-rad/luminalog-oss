import XCTest
@testable import LuminaLog

/// The commit engine against an in-memory vault and a fake catalog: every
/// interruption point, retries, two devices, conflicts, deletions and the
/// refusals that must stop the queue without losing a draft.
final class VaultSyncEngineTests: XCTestCase {

    private func entryText(_ snapshot: VaultSnapshot, _ id: String, _ h: VaultSyncHarness) throws -> String {
        try h.open(try XCTUnwrap(snapshot.state.liveRecord(id: id)).field("content"))
    }

    func testOneChangeReachesVaultAndCatalog() async throws {
        let h = try await VaultSyncHarness()
        let a = try await h.device("a")
        let operationId = try await a.engine.enqueue([try h.createEntry("e1", title: "One", content: "first words")])
        let before = await a.engine.status
        XCTAssertEqual(before.pending, 1)
        let status = await a.engine.drain()
        XCTAssertEqual(status.phase, .idle)
        XCTAssertEqual(status.pending, 0)
        let vault = try await h.vault()
        XCTAssertEqual(vault.revision, 1)
        XCTAssertEqual(vault.manifest?.operationId, operationId)
        XCTAssertEqual(try entryText(vault, "e1", h), "first words")
        XCTAssertEqual(h.catalog.headRevision, 1)
        XCTAssertEqual(h.catalog.liveItemIds(type: "entry"), ["e1"])
        let pendingCount = try await a.pending.count()
        XCTAssertEqual(pendingCount, 0)
    }

    // MARK: Interruptions at each of the three steps

    func testInterruptDuringStepOneThenRelaunchWritesOneRevision() async throws {
        let h = try await VaultSyncHarness()
        var a = try await h.device("a")
        try await a.engine.enqueue([try h.createEntry("e1", title: "One", content: "kept")])
        // The segment upload succeeds, the manifest upload never arrives.
        await a.store.failNextPut(prefix: VaultFormat.manifestPrefix, .before)
        let failed = await a.engine.drain()
        XCTAssertEqual(failed.phase, .offline)
        XCTAssertEqual(failed.pending, 1)
        let afterFailure = try await h.vault()
        XCTAssertEqual(afterFailure.revision, 0, "nothing is committed before the pointer write")

        a = try await h.device("a")
        let resumed = await a.engine.start()
        XCTAssertEqual(resumed.phase, .idle)
        let vault = try await h.vault()
        XCTAssertEqual(vault.revision, 1)
        XCTAssertEqual(try entryText(vault, "e1", h), "kept")
        XCTAssertEqual(h.catalog.acceptedRevisions, [1])
    }

    func testPointerWriteThatNeverArrivesIsRetriedAsTheSameRevision() async throws {
        let h = try await VaultSyncHarness()
        var a = try await h.device("a")
        let operationId = try await a.engine.enqueue([try h.createEntry("e1", title: "One", content: "kept")])
        await a.store.failNextPut(prefix: VaultFormat.pointerKey, .before)
        _ = await a.engine.drain()
        let row = try await a.pending.get(operationId)
        XCTAssertEqual(row?.state, .objectsUploaded, "the attempt is recorded before the pointer request leaves")
        XCTAssertEqual(row?.attempt?.revision, 1)

        a = try await h.device("a")
        _ = await a.engine.start()
        let vault = try await h.vault()
        XCTAssertEqual(vault.revision, 1)
        XCTAssertEqual(vault.manifest?.operationId, operationId)
        XCTAssertEqual(h.catalog.acceptedRevisions, [1])
    }

    func testLostResponseOfThePointerWriteDoesNotWriteASecondRevision() async throws {
        let h = try await VaultSyncHarness()
        var a = try await h.device("a")
        let operationId = try await a.engine.enqueue([try h.createEntry("e1", title: "One", content: "kept")])
        // Step 2 lands in storage, but the device never hears about it.
        await a.store.failNextPut(prefix: VaultFormat.pointerKey, .after)
        let failed = await a.engine.drain()
        XCTAssertEqual(failed.phase, .offline)
        let committed = try await h.vault()
        XCTAssertEqual(committed.revision, 1)
        XCTAssertEqual(h.catalog.headRevision, 0)
        let row = try await a.pending.get(operationId)
        XCTAssertEqual(row?.state, .objectsUploaded)

        a = try await h.device("a")
        let resumed = await a.engine.start()
        XCTAssertEqual(resumed.phase, .idle)
        let vault = try await h.vault()
        XCTAssertEqual(vault.revision, 1, "the settled attempt is not committed again")
        XCTAssertEqual(h.catalog.acceptedRevisions, [1])
        XCTAssertEqual(h.catalog.accepted.first?.operationId, operationId)
        let left = try await a.pending.count()
        XCTAssertEqual(left, 0)
    }

    func testInterruptBeforeAndAfterStepThreeIsSafeToRetry() async throws {
        let h = try await VaultSyncHarness()
        var a = try await h.device("a")
        let operationId = try await a.engine.enqueue([try h.createEntry("e1", title: "One", content: "kept")])
        // First the request never arrives, then the answer is lost after the catalog applied it.
        h.catalog.failCommits([.beforeApply])
        var status = await a.engine.drain()
        XCTAssertEqual(status.phase, .offline)
        var row = try await a.pending.get(operationId)
        XCTAssertEqual(row?.state, .pointerCommitted)
        XCTAssertEqual(h.catalog.headRevision, 0)

        a = try await h.device("a")
        h.catalog.failCommits([.afterApply])
        status = await a.engine.start()
        XCTAssertEqual(status.phase, .offline)
        XCTAssertEqual(h.catalog.headRevision, 1, "the catalog applied it; only the answer was lost")
        row = try await a.pending.get(operationId)
        XCTAssertEqual(row?.state, .pointerCommitted, "an unconfirmed change is never dropped")

        a = try await h.device("a")
        status = await a.engine.start()
        XCTAssertEqual(status.phase, .idle)
        XCTAssertEqual(status.pending, 0)
        XCTAssertEqual(h.catalog.acceptedRevisions, [1])
        let vault = try await h.vault()
        XCTAssertEqual(vault.revision, 1)
    }

    func testRetryingTwiceProducesOneRevision() async throws {
        let h = try await VaultSyncHarness()
        let a = try await h.device("a")
        try await a.engine.enqueue([try h.createEntry("e1", title: "One", content: "kept")])
        await a.store.failNextPut(prefix: VaultFormat.pointerKey, .after)
        h.catalog.failCommits([.afterApply])
        _ = await a.engine.drain()   // pointer lands, response lost
        _ = await a.engine.drain()   // settled; catalog applies, response lost
        let last = await a.engine.drain()
        XCTAssertEqual(last.phase, .idle)
        _ = await a.engine.drain()   // nothing left to do
        let vault = try await h.vault()
        XCTAssertEqual(vault.revision, 1)
        XCTAssertEqual(h.catalog.acceptedRevisions, [1])
        XCTAssertEqual(vault.state.entries.count, 1)
    }

    // MARK: Two devices

    func testTwoDevicesEditingDifferentItemsBothLand() async throws {
        let h = try await VaultSyncHarness()
        let a = try await h.device("a")
        let b = try await h.device("b")
        // Both devices read the empty head before either commits.
        _ = try await a.engine.head()
        _ = try await b.engine.head()
        try await a.engine.enqueue([try h.createEntry("from-a", title: "A", content: "written on a")])
        try await b.engine.enqueue([try h.createEntry("from-b", title: "B", content: "written on b")])
        let first = await a.engine.drain()
        let second = await b.engine.drain()
        XCTAssertEqual(first.phase, .idle)
        XCTAssertEqual(second.phase, .idle)
        XCTAssertTrue(second.notes.isEmpty, "independent edits rebase without a conflict")
        let vault = try await h.vault()
        XCTAssertEqual(vault.revision, 2)
        XCTAssertEqual(try entryText(vault, "from-a", h), "written on a")
        XCTAssertEqual(try entryText(vault, "from-b", h), "written on b")
        XCTAssertEqual(h.catalog.liveItemIds(type: "entry"), ["from-a", "from-b"])
        XCTAssertEqual(h.catalog.acceptedRevisions, [1, 2])
    }

    func testSameItemEditedOnTwoDevicesKeepsBothAsAConflictSibling() async throws {
        let h = try await VaultSyncHarness()
        let a = try await h.device("a")
        let b = try await h.device("b")
        try await a.engine.enqueue([try h.createEntry("e1", title: "One", content: "original")])
        _ = await a.engine.drain()
        let headOnA = try await a.engine.head(fresh: true)
        let headOnB = try await b.engine.head(fresh: true)
        let seenByA = try XCTUnwrap(headOnA.state.liveRecord(id: "e1"))
        let seenByB = try XCTUnwrap(headOnB.state.liveRecord(id: "e1"))

        try await a.engine.enqueue([try h.editEntry(seenByA, content: "edited on a")])
        try await b.engine.enqueue([try h.editEntry(seenByB, content: "edited on b")])
        _ = await a.engine.drain()
        let status = await b.engine.drain()
        XCTAssertEqual(status.phase, .idle)
        let note = try XCTUnwrap(status.notes.first)
        XCTAssertEqual(note.kind, .sibling)
        XCTAssertEqual(note.itemId, "e1")

        let vault = try await h.vault()
        XCTAssertEqual(try entryText(vault, "e1", h), "edited on a", "the first committed version keeps the ID")
        let siblingId = try XCTUnwrap(note.newItemId)
        let sibling = try XCTUnwrap(vault.state.liveRecord(id: siblingId))
        XCTAssertEqual(try h.open(sibling.field("content")), "edited on b")
        XCTAssertEqual(sibling.links, [VaultItemLink(rel: "conflictOf", id: "e1")])
        XCTAssertEqual(Set(h.catalog.liveItemIds(type: "entry")), ["e1", siblingId])
    }

    func testDeleteOnOneDeviceAndEditOnAnotherNeverUndeletes() async throws {
        let h = try await VaultSyncHarness()
        let a = try await h.device("a")
        let b = try await h.device("b")
        try await a.engine.enqueue([try h.createEntry("e1", title: "One", content: "original")])
        _ = await a.engine.drain()
        let headOnB = try await b.engine.head(fresh: true)
        let seenByB = try XCTUnwrap(headOnB.state.liveRecord(id: "e1"))

        try await a.engine.enqueue([.delete(id: "e1", itemType: "entry", deletedAtMs: h.tick())])
        _ = await a.engine.drain()
        try await b.engine.enqueue([try h.editEntry(seenByB, content: "edited after the delete")])
        let status = await b.engine.drain()
        XCTAssertEqual(status.phase, .idle)

        let vault = try await h.vault()
        XCTAssertNil(vault.state.liveRecord(id: "e1"), "the deletion stands")
        XCTAssertEqual(vault.state.latest["e1"]?.isTombstone, true)
        XCTAssertEqual(h.catalog.isDeleted("e1"), true)
        let note = try XCTUnwrap(status.notes.first)
        XCTAssertEqual(note.kind, .recovered)
        let copy = try XCTUnwrap(vault.state.liveRecord(id: try XCTUnwrap(note.newItemId)))
        XCTAssertEqual(try h.open(copy.field("content")), "edited after the delete")
        XCTAssertEqual(copy.links, [VaultItemLink(rel: "recoveredFrom", id: "e1")])

        // A second delete of the same item and a non-text change are dropped, not resurrected.
        try await b.engine.enqueue([.delete(id: "e1", itemType: "entry", deletedAtMs: h.tick())])
        var flag = VaultRecordPatch()
        flag.set = VaultJSONObject([("excludeFromShare", true)])
        try await b.engine.enqueue([.upsert(VaultUpsert(
            id: "e1", itemType: "entry", baseRev: seenByB.rev, result: flag.applied(to: seenByB.json), patch: flag,
            onDivergence: .sibling))])
        _ = await b.engine.drain()
        let after = try await h.vault()
        XCTAssertEqual(after.revision, vault.revision, "nothing to write: no revision is spent")
        XCTAssertEqual(after.state.latest["e1"]?.isTombstone, true)
    }

    func testMessagesFromTwoDevicesMergeByIdInTimeOrder() async throws {
        let h = try await VaultSyncHarness()
        let a = try await h.device("a")
        let b = try await h.device("b")
        let chat = VaultRecordDraft.conversation(
            id: "c1", createdAtMs: h.tick(), updatedAtMs: h.tick(), kind: "text",
            fields: [("title", try h.seal("Chat", "chats.title"))], batchCount: 0)
        try await a.engine.enqueue([.upsert(VaultUpsert(id: "c1", itemType: "conversation", baseRev: nil, result: chat.json, patch: nil, onDivergence: .overwrite))])
        _ = await a.engine.drain()
        _ = try await b.engine.head(fresh: true)
        func message(_ id: String, _ text: String, at ms: Int) throws -> VaultJSON {
            VaultRecordDraft.message(id: id, author: "user", atMs: ms, text: try h.seal(text, "messages.text"))
        }
        let t = h.tick()
        try await a.engine.enqueue([.appendMessages(conversationId: "c1", messages: [try message("m2", "second", at: t + 20)], onlyIfEmpty: false)])
        try await b.engine.enqueue([.appendMessages(conversationId: "c1", messages: [try message("m1", "first", at: t + 10)], onlyIfEmpty: false)])
        _ = await a.engine.drain()
        _ = await b.engine.drain()
        // The same turn sent again (a retried request) is not stored twice.
        try await b.engine.enqueue([.appendMessages(conversationId: "c1", messages: [try message("m1", "first", at: t + 10)], onlyIfEmpty: false)])
        _ = await b.engine.drain()
        let vault = try await h.vault()
        XCTAssertEqual(vault.state.messages(conversationId: "c1").map(\.id), ["m1", "m2"])
        XCTAssertEqual(vault.state.liveRecord(id: "c1")?.batchCount, 1)
    }

    // MARK: Reconcile

    func testReconnectReplaysRevisionsTheCatalogLacksEvenWhenTheWriterIsGone() async throws {
        let h = try await VaultSyncHarness()
        let a = try await h.device("a")
        try await a.engine.enqueue([try h.createEntry("e1", title: "One", content: "one")])
        try await a.engine.enqueue([try h.createEntry("e2", title: "Two", content: "two")])
        // Device a commits both revisions to the vault and is then lost before the catalog hears of either.
        h.catalog.failCommits([.beforeApply])
        _ = await a.engine.drain()
        h.catalog.failCommits([.beforeApply])
        _ = await a.engine.drain()
        let vaultHead = try await h.vault().revision
        XCTAssertGreaterThanOrEqual(vaultHead, 1)
        XCTAssertEqual(h.catalog.headRevision, 0)

        let b = try await h.device("b")
        let status = await b.engine.start()
        XCTAssertEqual(status.phase, .idle)
        XCTAssertEqual(h.catalog.headRevision, vaultHead, "another unlocked device brings the catalog to the vault head")
        XCTAssertTrue(h.catalog.liveItemIds(type: "entry").contains("e1"))
    }

    // MARK: Refusals that stop the queue and keep the drafts

    private func assertStops(_ block: VaultSyncBlock, sticky: Bool, arrange: (VaultSyncHarness) -> Void,
                             release: (VaultSyncHarness) -> Void, file: StaticString = #filePath, line: UInt = #line) async throws {
        let h = try await VaultSyncHarness()
        let a = try await h.device("a")
        arrange(h)
        let operationId = try await a.engine.enqueue([try h.createEntry("e1", title: "One", content: "draft")])
        let status = await a.engine.drain()
        XCTAssertEqual(status.phase, .blocked, file: file, line: line)
        XCTAssertEqual(status.block, block, file: file, line: line)
        XCTAssertEqual(status.pending, 1, file: file, line: line)
        let kept = try await a.pending.get(operationId)
        XCTAssertEqual(kept?.state, .staged, "the draft is kept untouched", file: file, line: line)
        let vault = try await h.vault()
        XCTAssertEqual(vault.revision, 0, "nothing was written to the vault", file: file, line: line)
        let puts = await a.store.puts
        XCTAssertTrue(puts.isEmpty, "no object was uploaded", file: file, line: line)

        release(h)
        let again = await a.engine.drain()
        if sticky {
            XCTAssertEqual(again.block, block, "a sticky block needs the account to be loaded again", file: file, line: line)
            let resumed = await a.engine.resume(storageGeneration: 1)
            XCTAssertEqual(resumed.phase, .idle, file: file, line: line)
        } else {
            XCTAssertEqual(again.phase, .idle, file: file, line: line)
        }
        let done = try await h.vault()
        XCTAssertEqual(done.revision, 1, file: file, line: line)
    }

    func testPausedWritesStopTheQueueAndKeepTheDraft() async throws {
        try await assertStops(.writesPaused, sticky: false, arrange: { $0.catalog.setWritesPaused(true) },
                              release: { $0.catalog.setWritesPaused(false) })
    }

    func testStaleGenerationStopsTheQueueAndKeepsTheDraft() async throws {
        try await assertStops(.staleGeneration, sticky: true, arrange: { $0.catalog.setStorageGeneration(2) },
                              release: { $0.catalog.setStorageGeneration(1) })
    }

    func testUpdateRequiredStopsTheQueueAndKeepsTheDraft() async throws {
        try await assertStops(.clientUpdateRequired, sticky: true, arrange: { $0.catalog.setMinFormatVersion(2) },
                              release: { $0.catalog.setMinFormatVersion(1) })
    }

    func testRefusalFromTheCommitRouteKeepsACommittedVaultChangePending() async throws {
        let h = try await VaultSyncHarness()
        let a = try await h.device("a")
        _ = await a.engine.start()
        let operationId = try await a.engine.enqueue([try h.createEntry("e1", title: "One", content: "draft")])
        // The pause begins between the account check and the catalog commit.
        await a.store.failNextPut(prefix: VaultFormat.pointerKey, .after)
        _ = await a.engine.drain()
        h.catalog.setWritesPaused(true)
        let status = await a.engine.drain()
        XCTAssertEqual(status.block, .writesPaused)
        let row = try await a.pending.get(operationId)
        XCTAssertNotNil(row, "the change stays queued")
        h.catalog.setWritesPaused(false)
        let done = await a.engine.drain()
        XCTAssertEqual(done.phase, .idle)
        XCTAssertEqual(h.catalog.acceptedRevisions, [1])
    }

    func testALockedAppKeepsTheQueue() async throws {
        let h = try await VaultSyncHarness()
        let pending = try VaultPendingOperationStore(uid: h.uid, directory: h.root.appendingPathComponent("locked"))
        let engine = try VaultSyncEngine(
            uid: h.uid, vaultId: h.vaultId, storageGeneration: 1, store: h.storage, catalog: h.catalog, pending: pending,
            deviceId: "ios-test", key: { throw VaultSyncEngineError.locked }, autoDrain: false)
        try await engine.enqueue([try h.createEntry("e1", title: "One", content: "draft")])
        let status = await engine.drain()
        XCTAssertEqual(status.block, .locked)
        XCTAssertEqual(status.pending, 1)
    }

    func testLostAcknowledgementRecoversAutomaticallyWithoutAnotherEdit() async throws {
        let h = try await VaultSyncHarness()
        let device = try await h.device("retry")
        let key = h.key
        let engine = try VaultSyncEngine(uid: h.uid, vaultId: h.vaultId, storageGeneration: 1,
            store: device.store, catalog: h.catalog, pending: device.pending,
            deviceId: try await device.pending.deviceId(), key: { key })
        await engine.start()
        await device.store.failNextPut(prefix: VaultFormat.pointerKey, .after)
        try await engine.enqueue([h.createEntry("retry", title: "One", content: "one")])
        let interrupted = await engine.drain()
        XCTAssertEqual(interrupted.phase, .offline)
        for _ in 0..<80 {
            if await engine.status.pending == 0 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let status = await engine.status
        XCTAssertEqual(status.pending, 0)
        let head = try await h.vault()
        XCTAssertEqual(head.revision, 1)
        await engine.dispose()
    }

    // MARK: Pending store

    func testPendingOperationsSurviveARelaunchWithTheirIdsAndMedia() async throws {
        let h = try await VaultSyncHarness()
        var a = try await h.device("a")
        let media = Data((0..<4096).map { UInt8($0 % 251) })
        let first = try await a.engine.enqueue([try h.createEntry("e1", title: "One", content: "one")],
                                               objects: [(key: "journals/e1/audio-1.m4a", bytes: media)])
        let second = try await a.engine.enqueue([.delete(id: "gone", itemType: "entry", deletedAtMs: h.tick())])
        let before = try await a.pending.list()

        a = try await h.device("a")   // a new process: nothing is shared but the folder
        let after = try await a.pending.list()
        XCTAssertEqual(after.map(\.operationId), [first, second])
        XCTAssertEqual(after, before, "every field of a staged operation is read back unchanged")
        let staged = try await a.pending.objects(for: after[0])
        XCTAssertEqual(staged.first?.key, "journals/e1/audio-1.m4a")
        XCTAssertEqual(staged.first?.bytes, media)
        let queued = await a.engine.pendingOperations()
        XCTAssertEqual(queued.count, 2)

        _ = await a.engine.start()
        let vault = try await h.vault()
        XCTAssertEqual(vault.manifest?.operationId, first, "the stable ID is the one the vault records")
        let stored = await h.storage.get("journals/e1/audio-1.m4a")
        XCTAssertEqual(stored?.bytes, media)
        let left = try await a.pending.count()
        XCTAssertEqual(left, 0)
    }

    func testAnUncommittedOperationIsNeverRemovedWithoutTheUser() async throws {
        let h = try await VaultSyncHarness()
        let a = try await h.device("a")
        let operationId = try await a.engine.enqueue([try h.createEntry("e1", title: "One", content: "one")])
        do {
            try await a.pending.complete(operationId)
            XCTFail("an uncommitted change must not be removable")
        } catch {
            XCTAssertEqual(error as? VaultPendingStoreError, .uncommitted(operationId: operationId))
        }
        do {
            try await a.pending.discard(operationId, confirmedByUser: false)
            XCTFail("a discard needs the user")
        } catch {
            XCTAssertEqual(error as? VaultPendingStoreError, .uncommitted(operationId: operationId))
        }
        var count = try await a.pending.count()
        XCTAssertEqual(count, 1)
        try await a.pending.discard(operationId, confirmedByUser: true)
        count = try await a.pending.count()
        XCTAssertEqual(count, 0)
    }

    func testAnotherAccountSeesNothingOfThisAccountsQueue() async throws {
        let h = try await VaultSyncHarness()
        let alice = try await h.device("phone")
        try await alice.engine.enqueue([try h.createEntry("e1", title: "Private", content: "alice only")])

        // The same install, another account signs in: same container folder.
        let bob = try VaultPendingOperationStore(uid: "bob", directory: alice.directory)
        let listed = try await bob.list()
        XCTAssertTrue(listed.isEmpty)
        let bobSeen = await bob.lastSeen()
        XCTAssertNil(bobSeen)
        let aliceDevice = try await alice.pending.deviceId()
        let bobDevice = try await bob.deviceId()
        XCTAssertNotEqual(aliceDevice, bobDevice)
        XCTAssertThrowsError(try VaultSyncEngine(
            uid: "bob", vaultId: h.vaultId, storageGeneration: 1, store: h.storage, catalog: h.catalog,
            pending: alice.pending, deviceId: "x", key: { [key = h.key] in key }, autoDrain: false))

        // Signing in as someone else removed nothing, and nothing on disk is readable text.
        let again = try VaultPendingOperationStore(uid: h.uid, directory: alice.directory)
        let kept = try await again.count()
        XCTAssertEqual(kept, 1)
        let files = try XCTUnwrap(FileManager.default.enumerator(at: alice.directory, includingPropertiesForKeys: nil))
        for case let url as URL in files where !url.hasDirectoryPath {
            let text = String(decoding: try Data(contentsOf: url), as: UTF8.self)
            XCTAssertFalse(text.contains("alice only"), "staged content is sealed")
            XCTAssertFalse(text.contains("Private"))
        }
    }

    func testADisposedEngineStagesAndSendsNothing() async throws {
        let h = try await VaultSyncHarness()
        let a = try await h.device("a")
        await a.engine.dispose()
        do {
            try await a.engine.enqueue([try h.createEntry("e1", title: "One", content: "one")])
            XCTFail("a disposed engine must refuse")
        } catch {
            XCTAssertEqual(error as? VaultCatalogError, .accountChanged)
        }
        _ = await a.engine.drain()
        XCTAssertEqual(h.catalog.accountCalls, 0)
        let puts = await a.store.puts
        XCTAssertTrue(puts.isEmpty)
    }

    // MARK: Planning

    func testPlanningIsRepeatable() async throws {
        let h = try await VaultSyncHarness()
        let a = try await h.device("a")
        try await a.engine.enqueue([try h.createEntry("e1", title: "One", content: "original")])
        _ = await a.engine.drain()
        let headOnA = try await a.engine.head()
        let base = try XCTUnwrap(headOnA.state.liveRecord(id: "e1"))
        let b = try await h.device("b")
        try await b.engine.enqueue([try h.editEntry(base, content: "remote")])
        _ = await b.engine.drain()
        let head = try await h.vault()
        let local = [try h.editEntry(base, content: "local")]
        let first = VaultPlanning.rebase(state: head.state, headRevision: head.revision, operationId: "op-1", mutations: local)
        let second = VaultPlanning.rebase(state: head.state, headRevision: head.revision, operationId: "op-1", mutations: local)
        XCTAssertEqual(first, second, "the same operation on the same head plans the same records and sibling IDs")
        XCTAssertEqual(first.notes.first?.kind, .sibling)
        let other = VaultPlanning.rebase(state: head.state, headRevision: head.revision, operationId: "op-2", mutations: local)
        XCTAssertNotEqual(first.notes.first?.newItemId, other.notes.first?.newItemId)
        XCTAssertEqual(VaultPlanning.derivedUUID("abc"), "ba7816bf-8f01-4fea-8141-40de5dae2223")
    }
}
