import XCTest
@testable import LuminaLog

extension VaultSyncHarness {
    /// A session over one device, as the app would hold it while unlocked.
    @MainActor
    func session(_ device: VaultTestDevice, cache: VaultEncryptedObjectCache? = nil) async -> VaultSession {
        let key = self.key
        let session = VaultSession(
            uid: device.engine.uid, vaultId: vaultId, store: device.store, catalog: catalog, engine: device.engine,
            key: { key }, objectCache: cache, now: { [weak self] in self?.tick() ?? 0 })
        await session.start()
        return session
    }
}

/// A date with whole milliseconds, so every store returns it unchanged.
private func at(_ ms: Int) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }

private func first<T>(_ stream: AsyncStream<T>) async -> T? {
    for await value in stream { return value }
    return nil
}

/// The same behaviour is asked of the existing mocks and of the vault
/// repositories: once reading through changes that are only staged on the
/// device, and once after every change was committed.
@MainActor
final class VaultRepositoryConformanceTests: XCTestCase {

    func testJournalPersonaContext() async throws {
        let harness = try await VaultSyncHarness(uid: MockData.userId)
        let device = try await harness.device("a")
        let session = await harness.session(device)
        let chats = VaultChatRepository(session: session)
        for kind in [ChatKind.text, .voice] {
            let chat = try await chats.createCompanionChat(
                kind: kind, name: "Guide", personaId: "guide", sharing: true, save: true,
                journalId: "entry-1", journalTitle: "River walk"
            )
            XCTAssertEqual(chat.journalTitle, "River walk")
            let rows = try await chats.fetchAllChatsWithSource().chats
            let stored = try XCTUnwrap(rows.first { $0.id == chat.id })
            XCTAssertEqual(stored.journalId, "entry-1")
            XCTAssertEqual(stored.personaId, "guide")
            let privateChat = try await chats.createCompanionChat(
                kind: kind, name: "Guide", personaId: "guide", sharing: false, save: false,
                journalId: "entry-1", journalTitle: "River walk"
            )
            XCTAssertNil(privateChat.journalId)
            XCTAssertNil(privateChat.journalTitle)
        }
    }

    private struct Subject {
        let name: String
        let journal: JournalRepository
        let chat: ChatRepository
        /// Called after every write. For the vault it commits, or does nothing.
        let settle: () async -> Void
        let keep: [Any]
    }

    private func subjects() async throws -> [Subject] {
        var out = [Subject(name: "mock", journal: MockJournalRepository(entries: []),
                           chat: MockChatRepository(chats: [], messages: [:]), settle: {}, keep: [])]
        for committed in [false, true] {
            let h = try await VaultSyncHarness(uid: MockData.userId)
            let device = try await h.device("a")
            let session = await h.session(device)
            out.append(Subject(
                name: committed ? "vault, committed" : "vault, staged only",
                journal: VaultJournalRepository(session: session), chat: VaultChatRepository(session: session),
                settle: {
                    guard committed else { return }
                    let status = await device.engine.drain()
                    XCTAssertEqual(status.phase, .idle)
                },
                keep: [h, session]))
        }
        return out
    }

    private let base = 1_765_800_000_000

    private func entry(_ id: String, _ offset: Int, title: String? = nil, content: String = "some words here") -> JournalEntry {
        JournalEntry(
            id: id, userId: MockData.userId, type: .text, title: title ?? "Entry \(id)", createdAt: at(base + offset * 60_000),
            updatedAt: at(base + offset * 60_000), content: content, wordCount: 3)
    }

    func testJournalConformance() async throws {
        for s in try await subjects() {
            let repo = s.journal
            // Create, read back alone and in the list.
            var voice = entry("voice-1", 30, content: "spoken words")
            voice.type = .voice
            voice.promptText = "What happened today?"
            voice.media = [MediaItem(s3Key: "users/\(MockData.userId)/journals/voice-1/audio-1.m4a", kind: .audio, durationSec: 12.5)]
            try await repo.save(voice)
            await s.settle()
            let opened = await first(repo.entry(id: "voice-1"))
            let read = try XCTUnwrap(opened ?? nil, s.name)
            XCTAssertEqual(read.title, voice.title, s.name)
            XCTAssertEqual(read.content, "spoken words", s.name)
            XCTAssertEqual(read.type, .voice, s.name)
            XCTAssertEqual(read.createdAt, voice.createdAt, s.name)
            XCTAssertEqual(read.media, voice.media, s.name)
            XCTAssertEqual(read.promptText, "What happened today?", s.name)
            XCTAssertEqual(read.userId, MockData.userId, s.name)

            // 24 more entries: pages of 20, newest first, the second page strictly older.
            for index in 0..<24 { try await repo.save(entry("e\(index)", index)) }
            await s.settle()
            let pageOne = try await repo.entries(after: nil, limit: 20)
            XCTAssertEqual(pageOne.count, 20, s.name)
            XCTAssertEqual(pageOne.first?.id, "voice-1", s.name)
            XCTAssertEqual(pageOne.map(\.createdAt), pageOne.map(\.createdAt).sorted(by: >), s.name)
            let pageTwo = try await repo.entries(after: pageOne.last?.createdAt, limit: 20)
            XCTAssertEqual(pageTwo.map(\.id), ["e4", "e3", "e2", "e1", "e0"], s.name)
            let recent = await first(repo.recentEntries(limit: 3))
            XCTAssertEqual(recent?.map(\.id), ["voice-1", "e23", "e22"], s.name)
            let all = try await repo.fetchAllEntries()
            XCTAssertEqual(all.count, 25, s.name)
            let some = try await repo.fetchEntries(ids: ["e3", "missing", "e7"])
            XCTAssertEqual(Set(some.map(\.id)), ["e3", "e7"], s.name)
            let sameDay = try await repo.countEntries(on: at(base), excluding: "e0")
            XCTAssertEqual(sameDay, all.filter { Calendar.current.isDate($0.createdAt, inSameDayAs: at(base)) && $0.id != "e0" }.count, s.name)

            // Content update with an appended recording.
            let more = MediaItem(s3Key: "users/\(MockData.userId)/journals/voice-1/audio-2.m4a", kind: .audio, durationSec: 4)
            try await repo.updateContent(id: "voice-1", content: "spoken words and more", wordCount: 4,
                                         contentEditedAt: at(base + 99_000), appendedMedia: [more])
            await s.settle()
            var now = try await repo.fetchEntries(ids: ["voice-1"]).first
            XCTAssertEqual(now?.content, "spoken words and more", s.name)
            XCTAssertEqual(now?.wordCount, 4, s.name)
            XCTAssertEqual(now?.contentEditedAt, at(base + 99_000), s.name)
            XCTAssertEqual(now?.media.map(\.s3Key), voice.media.map(\.s3Key) + [more.s3Key], s.name)

            // A user edit, AI fields, the share flag.
            try await repo.applyEntryEdit(id: "e1", title: "Renamed", content: "rewritten text", wordCount: 2,
                                          contentEditedAt: at(base + 120_000), edit: EditRecord(editedAt: at(base + 120_000), fields: ["title", "content"]))
            let summary = AIGeneration(text: "A summary", generatedAt: at(base + 130_000), model: "m1")
            let prompts = AIPrompts(items: ["One?", "Two?"], generatedAt: at(base + 130_000), model: "m1")
            try await repo.updateAIFields(id: "e1", title: nil, summary: summary, insights: nil, prompts: prompts)
            try await repo.setExcludeFromShare(entryId: "e1", value: true)
            await s.settle()
            now = try await repo.fetchEntries(ids: ["e1"]).first
            XCTAssertEqual(now?.title, "Renamed", s.name)
            XCTAssertEqual(now?.content, "rewritten text", s.name)
            XCTAssertEqual(now?.editHistory, [EditRecord(editedAt: at(base + 120_000), fields: ["title", "content"])], s.name)
            XCTAssertEqual(now?.summary, summary, s.name)
            XCTAssertEqual(now?.prompts, prompts, s.name)
            XCTAssertNil(now?.insights, s.name)
            XCTAssertEqual(now?.excludeFromShare, true, s.name)

            // A later save without AI fields keeps the ones stored before.
            var again = try XCTUnwrap(now)
            again.summary = nil
            again.prompts = nil
            again.title = "Renamed again"
            try await repo.save(again)
            await s.settle()
            now = try await repo.fetchEntries(ids: ["e1"]).first
            XCTAssertEqual(now?.title, "Renamed again", s.name)
            XCTAssertEqual(now?.summary, summary, s.name)

            // Delete: gone from every read, and no update brings it back.
            try await repo.delete(id: "e2")
            await s.settle()
            let gone = await first(repo.entry(id: "e2"))
            XCTAssertNil(gone ?? nil, s.name)
            let afterDelete = try await repo.fetchAllEntries()
            XCTAssertEqual(afterDelete.count, 24, s.name)
            XCTAssertFalse(afterDelete.contains { $0.id == "e2" }, s.name)
            for attempt in 0..<3 {
                do {
                    if attempt == 0 { try await repo.updateContent(id: "e2", content: "back", wordCount: 1, contentEditedAt: at(base), appendedMedia: []) }
                    if attempt == 1 { try await repo.updateAIFields(id: "e2", title: nil, summary: summary, insights: nil, prompts: nil) }
                    if attempt == 2 { try await repo.applyEntryEdit(id: "nobody", title: "x", content: "y", wordCount: 1, contentEditedAt: nil, edit: EditRecord(editedAt: at(base), fields: [])) }
                    XCTFail("an update of a missing entry must throw (\(s.name), \(attempt))")
                } catch JournalRepositoryError.entryNotFound {
                } catch {
                    XCTFail("unexpected error \(error) (\(s.name))")
                }
            }
            await s.settle()
            let still = try await repo.fetchEntries(ids: ["e2"])
            XCTAssertTrue(still.isEmpty, s.name)
        }
    }

    func testChatConformance() async throws {
        for s in try await subjects() {
            let repo = s.chat
            let chat = try await repo.createChat(kind: .text, title: "New chat", journalId: nil, journalTitle: nil, mirrorId: "mirror-1")
            let other = try await repo.createChat(kind: .voice, title: "Call")
            await s.settle()
            var listed = try await repo.fetchAllChatsWithSource().chats
            XCTAssertEqual(Set(listed.map(\.id)), [chat.id, other.id], s.name)
            XCTAssertEqual(listed.first { $0.id == chat.id }?.mirrorId, "mirror-1", s.name)
            XCTAssertEqual(listed.first { $0.id == other.id }?.kind, .voice, s.name)

            // One conversation turn and a reply with sources, then a third message.
            let later = Int(Date().timeIntervalSince1970 * 1000) + 3_600_000
            let question = ChatMessage(id: "m1", role: .user, text: "What did I write about?", createdAt: at(later))
            let answer = ChatMessage(
                id: "m2", role: .assistant, text: "About the sea.", createdAt: at(later + 1000),
                sources: [MessageSource(journalId: "e1", snippet: "the sea", title: "Sea", type: "text", date: "2026-12-15", score: 0.5)],
                modelUsage: ConversationModelUsage(textModelID: "model-x"))
            try await repo.appendMessage(question, to: chat.id)
            await s.settle()
            try await repo.appendMessage(answer, to: chat.id)
            try await repo.appendMessage(ChatMessage(id: "m3", role: .user, text: "Thanks", createdAt: at(later + 2000)), to: chat.id)
            await s.settle()
            let messages = try await repo.fetchMessages(chatId: chat.id)
            XCTAssertEqual(messages.map(\.id), ["m1", "m2", "m3"], s.name)
            XCTAssertEqual(messages.map(\.text), ["What did I write about?", "About the sea.", "Thanks"], s.name)
            XCTAssertEqual(messages[1], answer, s.name)
            let streamed = await first(repo.messages(chatId: chat.id))
            XCTAssertEqual(streamed?.count, 3, s.name)
            let history = try await repo.conversationHistory(chatId: chat.id, interviewId: nil)
            XCTAssertEqual(history.map(\.id), ["m1", "m2", "m3"], s.name)

            listed = await first(repo.chats()) ?? []
            XCTAssertEqual(listed.first?.id, chat.id, "the chat with the newest message is first (\(s.name))")
            XCTAssertEqual(listed.first?.lastMessageAt, at(later + 2000), s.name)

            try await repo.updateChatTitle(id: chat.id, title: "The sea")
            await s.settle()
            listed = try await repo.fetchAllChatsWithSource().chats
            XCTAssertEqual(listed.first { $0.id == chat.id }?.title, "The sea", s.name)

            try await repo.deleteChat(id: chat.id)
            await s.settle()
            listed = try await repo.fetchAllChatsWithSource().chats
            XCTAssertEqual(listed.map(\.id), [other.id], s.name)
            let left = try await repo.fetchMessages(chatId: chat.id)
            XCTAssertTrue(left.isEmpty, s.name)
        }
    }
}

/// What only the vault repositories do: bounded reads, caches, two clients, the end of a session.
@MainActor
final class VaultRepositoryTests: XCTestCase {

    private let base = 1_765_800_000_000

    private func seed(_ h: VaultSyncHarness, entries: Int) async throws {
        let writer = try await h.device("writer")
        // Three commits, so the timeline spans more than one stored object.
        for chunk in stride(from: 0, to: entries, by: 15) {
            try await writer.engine.enqueue(try (chunk..<min(chunk + 15, entries)).map {
                try h.createEntry("e\(String(format: "%03d", $0))", title: "Title \($0)", content: "body \($0)", at: base + $0 * 1000)
            })
        }
        let status = await writer.engine.drain()
        XCTAssertEqual(status.phase, .idle)
    }

    func testTimelineEntryOpenAndAConversationTurnNeverReadTheWholeLibrary() async throws {
        let h = try await VaultSyncHarness()
        try await seed(h, entries: 45)
        let device = try await h.device("reader")
        let session = await h.session(device)
        let journal = VaultJournalRepository(session: session)
        let chats = VaultChatRepository(session: session)

        // Timeline: one catalog page of 20, and only the objects that page names.
        let page = try await journal.entries(after: nil, limit: 20)
        XCTAssertEqual(page.map(\.id), (25..<45).reversed().map { "e\(String(format: "%03d", $0))" })
        XCTAssertEqual(page.first?.content, "body 44")
        XCTAssertEqual(session.stats.timelinePages, 1)
        XCTAssertEqual(session.stats.wholeLibraryReads, 0)
        XCTAssertEqual(session.stats.headReads, 0)
        XCTAssertLessThanOrEqual(session.stats.objectFetches, 2, "20 rows live in at most two of the three stored objects")
        XCTAssertEqual(h.catalog.timelineCalls, 1)

        // Entry open: one lookup by ID, no list.
        session.resetStats()
        let opened = await first(journal.entry(id: "e003"))
        XCTAssertEqual((opened ?? nil)?.title, "Title 3")
        XCTAssertEqual(session.stats.itemLookups, 1)
        XCTAssertEqual(session.stats.timelinePages, 0)
        XCTAssertEqual(session.stats.wholeLibraryReads, 0)
        XCTAssertEqual(session.stats.headReads, 0)
        XCTAssertLessThanOrEqual(session.stats.objectFetches, 1)

        // A conversation turn: the question, the reply, and the history sent to the model.
        let chat = try await chats.createChat(kind: .text, title: "Chat")
        _ = await device.engine.drain()
        session.resetStats()
        let timelineBefore = h.catalog.timelineCalls
        try await chats.appendMessage(ChatMessage(id: "q", role: .user, text: "Question", createdAt: at(h.tick())), to: chat.id)
        let history = try await chats.conversationHistory(chatId: chat.id, interviewId: nil)
        try await chats.appendMessage(ChatMessage(id: "r", role: .assistant, text: "Reply", createdAt: at(h.tick())), to: chat.id)
        _ = await device.engine.drain()
        let shown = try await chats.fetchMessages(chatId: chat.id)
        XCTAssertEqual(history.map(\.id), ["q"])
        XCTAssertEqual(shown.map(\.id), ["q", "r"])
        XCTAssertEqual(session.stats.wholeLibraryReads, 0)
        XCTAssertEqual(session.stats.headReads, 0)
        XCTAssertEqual(session.stats.timelinePages, 0)
        XCTAssertEqual(h.catalog.timelineCalls, timelineBefore)

        // The one whole-library read is counted when something does ask for it.
        _ = try await journal.fetchAllEntries()
        XCTAssertEqual(session.stats.wholeLibraryReads, 1)
        XCTAssertEqual(session.stats.timelinePages, 3, "45 entries are paged 20 at a time")
    }

    func testTheVaultCodeNeverImportsFirestore() throws {
        // ios/LuminaLogTests/Vault/Sync/<this file> -> ios/LuminaLog/Core/Vault
        let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let vault = ios.appendingPathComponent("LuminaLog/Core/Vault")
        var checked = 0
        let files = try XCTUnwrap(FileManager.default.enumerator(at: vault, includingPropertiesForKeys: nil))
        for case let url as URL in files where url.pathExtension == "swift" {
            let source = try String(contentsOf: url, encoding: .utf8)
            XCTAssertFalse(source.contains("import Firebase"), "\(url.lastPathComponent) imports Firebase")
            XCTAssertFalse(source.contains("Firestore.firestore"), "\(url.lastPathComponent) reads Firestore")
            checked += 1
        }
        XCTAssertGreaterThan(checked, 15)
    }

    func testEncryptedObjectsAreCachedOnDiskWithinACapAndDecryptedValuesOnlyInMemory() async throws {
        let h = try await VaultSyncHarness()
        try await seed(h, entries: 30)
        let folder = h.root.appendingPathComponent("object-cache")
        let cache = try VaultEncryptedObjectCache(uid: h.uid, directory: folder)
        var device = try await h.device("reader")
        var session = await h.session(device, cache: cache)
        _ = try await VaultJournalRepository(session: session).entries(after: nil, limit: 20)
        XCTAssertGreaterThan(session.stats.objectFetches, 0)
        XCTAssertGreaterThan(session.decodedCount, 0)
        let cachedBytes = await cache.totalBytes()
        XCTAssertGreaterThan(cachedBytes, 0)
        for case let url as URL in try XCTUnwrap(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)) where !url.hasDirectoryPath {
            let text = String(decoding: try Data(contentsOf: url), as: UTF8.self)
            XCTAssertFalse(text.contains("body 2"), "the disk cache holds ciphertext only")
            XCTAssertFalse(text.contains("Title"))
        }
        await session.dispose()
        XCTAssertEqual(session.decodedCount, 0, "decrypted values do not outlive the session")

        // A new session: the same rows come from the disk cache, nothing is downloaded again.
        device = try await h.device("reader")
        session = await h.session(device, cache: cache)
        let again = try await VaultJournalRepository(session: session).entries(after: nil, limit: 20)
        XCTAssertEqual(again.count, 20)
        XCTAssertEqual(session.stats.objectFetches, 0)
        XCTAssertGreaterThan(session.stats.diskCacheHits, 0)

        // Another account on the same install shares nothing.
        let others = try VaultEncryptedObjectCache(uid: "bob", directory: folder)
        let bobBytes = await others.totalBytes()
        XCTAssertEqual(bobBytes, 0)

        // The cap evicts the entries used longest ago.
        let small = try VaultEncryptedObjectCache(uid: "cap", directory: folder, maxBytes: 2500)
        for index in 0..<5 {
            await small.put("vault/segments/aa/\(index)", Data(repeating: UInt8(index), count: 1000))
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let total = await small.totalBytes()
        XCTAssertLessThanOrEqual(total, 2500)
        let oldest = await small.get("vault/segments/aa/0")
        let newest = await small.get("vault/segments/aa/4")
        XCTAssertNil(oldest)
        XCTAssertNotNil(newest)
        await small.put(VaultFormat.pointerKey, Data("mutable".utf8))
        let pointer = await small.get(VaultFormat.pointerKey)
        XCTAssertNil(pointer, "a mutable object is never cached")

        var bounded = VaultBoundedCache<String, Int>(maxCount: 3, maxCost: 10)
        for index in 0..<6 { bounded.set("k\(index)", index, cost: 2) }
        XCTAssertEqual(bounded.count, 3)
        XCTAssertNil(bounded.get("k0"))
        bounded.set("big", 1, cost: 9)
        XCTAssertLessThanOrEqual(bounded.totalCost, 10)
    }

    func testThumbnailsResolveInOneBatchAndOriginalsOnDemand() async throws {
        let h = try await VaultSyncHarness()
        let writer = try await h.device("writer")
        let original = Data((0..<6000).map { UInt8($0 % 251) })
        let thumbnail = Data((0..<300).map { UInt8($0 % 13) })
        try await writer.engine.enqueue([try h.createEntry("e1", title: "Photo", content: "a photo")], objects: [
            (key: "journals/e1/photo-1.jpg", bytes: try VaultMedia.encrypt(original, key: h.key)),
            (key: "journals/e1/photo-1-thumb.jpg", bytes: try VaultMedia.encrypt(thumbnail, key: h.key)),
        ])
        _ = await writer.engine.drain()
        let session = await h.session(try await h.device("reader"))
        let thumbnails = try await session.thumbnails(refs: ["journals/e1/photo-1-thumb.jpg", "journals/e1/none.jpg"])
        XCTAssertEqual(thumbnails, ["journals/e1/photo-1-thumb.jpg": thumbnail])
        XCTAssertEqual(session.stats.objectFetches, 2, "only the thumbnails were asked for")
        let full = try await session.originalMedia(ref: "journals/e1/photo-1.jpg")
        XCTAssertEqual(full, original)
        XCTAssertEqual(session.stats.objectFetches, 3)
    }

    func testFirstPageAndLiveReadersShareOneCatalogRead() async throws {
        let harness = try await VaultSyncHarness()
        let device = try await harness.device("reader")
        let session = await harness.session(device)
        let journal = VaultJournalRepository(session: session)
        _ = try await journal.entries(after: nil, limit: 20)
        let streams = (0..<8).map { _ in journal.recentEntries(limit: 10) }
        for stream in streams { _ = await first(stream) }
        XCTAssertEqual(harness.catalog.timelineCalls, 1)
        await session.dispose()
    }

    func testJournalOnlyStagesCompletedContent() async throws {
        let h = try await VaultSyncHarness()
        let device = try await h.device("capture")
        let session = await h.session(device)
        let journal = VaultJournalRepository(session: session)
        var entry = JournalEntry(id: "capture", userId: h.uid, type: .hand, title: "Page",
                                 createdAt: at(base), updatedAt: at(base), content: "Body")
        for status in [ProcessingStatus.processing, .uploading, .failed, .processing, .saving, .ready] {
            entry.processingStatus = status
            try await journal.save(entry)
        }
        let operations = await device.engine.pendingOperations()
        XCTAssertEqual(operations.count, 1)
        let record = try await session.record(id: entry.id)
        XCTAssertNil(record?["meta"]?["processingStatus"])
        XCTAssertNil(record?["meta"]?["processingError"])
        _ = await device.engine.drain()
        session.resetStats()
        entry.updatedAt = at(base + 500)
        try await journal.save(entry)
        let duplicates = await device.engine.pendingOperations()
        XCTAssertTrue(duplicates.isEmpty)
        XCTAssertEqual(session.stats.itemLookups, 0)
    }

    func testDemandPagingAndReportIsolation() async throws {
        let h = try await VaultSyncHarness()
        let writer = try await h.device("writer")
        let source = await h.session(writer)
        let chats = VaultChatRepository(session: source)
        for i in 0..<23 { _ = try await chats.createChat(kind: .text, title: "Chat \(i)") }
        _ = await writer.engine.drain()
        let reader = try await h.device("reader")
        let session = await h.session(reader)
        let model = ChatListViewModel(chats: VaultChatRepository(session: session))
        await model.start()
        XCTAssertEqual(model.chats.count, 20)
        XCTAssertEqual(session.stats.timelinePages, 1)
        await model.loadMore(after: try XCTUnwrap(model.chats.first?.id))
        XCTAssertEqual(session.stats.timelinePages, 1)
        let entries = VaultJournalRepository(session: session)
        var stream = entries.recentEntries(limit: 20).makeAsyncIterator()
        _ = await stream.next()
        let start = session.stats.timelinePages
        try await session.stage([.delete(id: "unused-report", itemType: "report", deletedAtMs: base)])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(session.stats.timelinePages, start)
        await model.loadMore(after: try XCTUnwrap(model.chats.last?.id))
        XCTAssertEqual(Set(model.chats.map(\.id)).count, 23)
        XCTAssertEqual(session.stats.timelinePages, start + 1)
        await model.loadMore(after: try XCTUnwrap(model.chats.last?.id))
        XCTAssertEqual(session.stats.timelinePages, start + 1)
        model.stop()
        await session.dispose()
    }

    func testAStreamEmitsAgainAfterAStagedAndACommittedChange() async throws {
        let h = try await VaultSyncHarness()
        let device = try await h.device("a")
        let session = await h.session(device)
        let journal = VaultJournalRepository(session: session)
        var iterator = journal.recentEntries(limit: 20).makeAsyncIterator()
        let empty = await iterator.next()
        XCTAssertEqual(empty?.count, 0)
        try await journal.save(JournalEntry(id: "e1", userId: h.uid, type: .text, title: "T", createdAt: at(base), updatedAt: at(base), content: "c"))
        let staged = await iterator.next()
        XCTAssertEqual(staged?.map(\.id), ["e1"], "a change is visible before it is uploaded")
        _ = await device.engine.drain()
        let committed = await iterator.next()
        XCTAssertEqual(committed?.map(\.id), ["e1"])
    }

    func testEndingTheSessionStopsReadsWritesAndStreams() async throws {
        let h = try await VaultSyncHarness()
        try await seed(h, entries: 3)
        let device = try await h.device("a")
        let session = await h.session(device)
        let journal = VaultJournalRepository(session: session)
        _ = try await journal.entries(after: nil, limit: 20)
        let stream = journal.entry(id: "e001")
        await session.dispose()
        await device.engine.dispose()
        do {
            try await journal.delete(id: "e001")
            XCTFail("a closed session must not stage")
        } catch {
            XCTAssertEqual(error as? VaultCatalogError, .accountChanged)
        }
        var seen = 0
        for await _ in stream { seen += 1 }
        XCTAssertLessThanOrEqual(seen, 1, "the stream ends with the session")
        XCTAssertEqual(session.decodedCount, 0)
        let pending = try await device.pending.count()
        XCTAssertEqual(pending, 0)
    }

    func testRecordsMatchWhatTheWebClientAndTheMigratorWrite() async throws {
        let h = try await VaultSyncHarness()
        let device = try await h.device("a")
        let session = await h.session(device)
        var entry = JournalEntry(id: "e1", userId: h.uid, type: .hand, title: "T", createdAt: at(base), updatedAt: at(base), content: "c", wordCount: 1)
        entry.summary = AIGeneration(text: "s", generatedAt: at(base + 5), model: "m")
        entry.prompts = AIPrompts(items: ["p0", "p1"], generatedAt: at(base + 6), model: "m")
        entry.media = [MediaItem(s3Key: "users/\(h.uid)/journals/e1/page-1.jpg", kind: .image, width: 10, height: 20,
                                 thumbnailS3Key: "users/\(h.uid)/journals/e1/page-1-thumb.jpg")]
        try await VaultJournalRepository(session: session).save(entry)
        let chats = VaultChatRepository(session: session)
        let chat = try await chats.createInterviewChat(title: "Sitting", interviewId: "int-1", section: "childhood", item: "q1")
        _ = await device.engine.drain()
        try await chats.appendMessage(ChatMessage(id: "m1", role: .user, text: "hello", createdAt: at(base + 9), voiceSequence: 1), to: chat.id)
        try await chats.updateRecording(chatId: chat.id, recordingPath: "users/\(h.uid)/voice/call-9.m4a", durationSeconds: 61)
        try await chats.updateInterviewProgress(chatId: chat.id, item: "q2", sectionDone: true)
        _ = await device.engine.drain()

        let vault = try await h.vault()
        let record = try XCTUnwrap(vault.state.liveRecord(id: "e1"))
        XCTAssertEqual(record.entryType, "handwriting")
        XCTAssertEqual(record.meta?["sourceType"]?.stringValue, "hand")
        XCTAssertEqual(record.fields.map(\.name).sorted(), ["content", "summary.text", "title"])
        XCTAssertEqual(record.field("title")?.aad, "journals.title")
        XCTAssertEqual(record.field("summary.text")?.aad, "journals.summary.text")
        XCTAssertEqual(record.prompts.map(\.aad), ["journals.prompts.items.0", "journals.prompts.items.1"])
        XCTAssertEqual(record.meta?["summary"]?["generatedAtMs"]?.safeInt, base + 5)
        XCTAssertEqual(record.attachments.first?.ref, "journals/e1/page-1.jpg")
        XCTAssertEqual(record.attachments.first?.thumbnailRef, "journals/e1/page-1-thumb.jpg")
        XCTAssertEqual(record.json["graph"]?["generation"]?.safeInt, 1)
        XCTAssertEqual(record.json["links"]?.arrayValue?.count, 0)

        let conversation = try XCTUnwrap(vault.state.liveRecord(id: chat.id))
        XCTAssertEqual(conversation.kind, "voice")
        XCTAssertEqual(conversation.field("title")?.aad, "chats.title")
        XCTAssertEqual(conversation.json["interview"]?["id"]?.stringValue, "int-1")
        XCTAssertEqual(conversation.json["interview"]?["item"]?.stringValue, "q2")
        XCTAssertEqual(conversation.json["interview"]?["sectionDone"]?.boolValue, true)
        XCTAssertEqual(conversation.sessions.first?.sessionId, "call-9")
        XCTAssertEqual(conversation.sessions.first?.recordingRef, "voice/call-9.m4a")
        XCTAssertEqual(conversation.batchCount, 1)
        let message = try XCTUnwrap(vault.state.messages(conversationId: chat.id).first)
        XCTAssertEqual(vault.state.latest[chat.id + "#000000"]?.type, "messages")
        XCTAssertEqual(message.author, "user")
        XCTAssertEqual(message.inputMode, "voice")
        XCTAssertEqual(message.voiceSequence, 1)
        XCTAssertEqual(message.text?.aad, "messages.text")
        XCTAssertEqual(h.catalog.liveItemIds(type: "conversation"), [chat.id])
        XCTAssertEqual(h.catalog.liveItemIds(type: "messages"), [chat.id + "#000000"])

        let read = try await chats.fetchAllChatsWithSource().chats.first
        XCTAssertEqual(read?.recordingPath, "users/\(h.uid)/voice/call-9.m4a")
        XCTAssertEqual(read?.recordingDurationSeconds, 61)
        XCTAssertEqual(read?.interviewItem, "q2")
        XCTAssertEqual(read?.interviewSectionDone, true)
    }
}
