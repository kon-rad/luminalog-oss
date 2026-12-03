import XCTest
@testable import LuminaLog

private actor FakeRag: RagServing {
    var indexed: [(entryId: String, dayIndex: Int, chunks: [String])] = []
    var deleted: [String] = []
    var refs: [ChunkRef] = [
        ChunkRef(entryId: "e1", chunkIndex: 0, score: 0.9),
        ChunkRef(entryId: "e1", chunkIndex: 2, score: 0.7), // same entry, lower rank
        ChunkRef(entryId: "e2", chunkIndex: 1, score: 0.6),
    ]

    func index(entryId: String, type: String, dayIndex: Int, wordCount: Int, chunks: [String]) async throws {
        indexed.append((entryId, dayIndex, chunks))
    }
    func search(query: String, topK: Int) async throws -> [ChunkRef] { refs }
    func delete(entryId: String) async throws { deleted.append(entryId) }
}

final class ServerSemanticIndexTests: XCTestCase {

    func testIndexEntryChunksAndForwards() async throws {
        let rag = FakeRag()
        // 2020-06-01T00:00:00Z → day index 18414 (days since epoch, UTC).
        let created = Date(timeIntervalSince1970: 1_590_969_600)
        try await ServerSemanticIndex(rag: rag).indexEntry(id: "e1", text: "hello world", createdAt: created)
        let indexed = await rag.indexed
        XCTAssertEqual(indexed.first?.entryId, "e1")
        XCTAssertEqual(indexed.first?.chunks, JournalChunker.chunks(of: "hello world"))
        XCTAssertEqual(indexed.first?.dayIndex, 18414)
    }

    func testDayIndexIsUTCDaysSinceEpoch() {
        XCTAssertEqual(ServerSemanticIndex.dayIndex(for: Date(timeIntervalSince1970: 0)), 0)
        XCTAssertEqual(ServerSemanticIndex.dayIndex(for: Date(timeIntervalSince1970: 86_400)), 1)
        XCTAssertEqual(ServerSemanticIndex.dayIndex(for: Date(timeIntervalSince1970: 86_399)), 0)
    }

    func testSearchDedupesEntryIdsPreservingBestRank() async throws {
        let ids = try await ServerSemanticIndex(rag: FakeRag()).search(query: "q", k: 8)
        XCTAssertEqual(ids, ["e1", "e2"]) // e1 first (0.9), deduped; e2 second
    }

    func testSearchChunksReturnsRawRefs() async throws {
        let refs = try await ServerSemanticIndex(rag: FakeRag()).searchChunks(query: "q", k: 8)
        XCTAssertEqual(refs.count, 3)
        XCTAssertEqual(refs.first, ChunkRef(entryId: "e1", chunkIndex: 0, score: 0.9))
    }

    func testRemoveEntryDeletes() async throws {
        let rag = FakeRag()
        try await ServerSemanticIndex(rag: rag).removeEntry(id: "e9")
        let deleted = await rag.deleted
        XCTAssertEqual(deleted, ["e9"])
    }
}

private final class BackfillStubTokenProvider: TokenProvider {
    func idToken(forceRefresh: Bool) async throws -> String { "test-token" }
}

private actor FlakyRag: RagServing {
    var failIds: Set<String>
    var indexedIds: [String] = []

    init(failIds: Set<String> = []) {
        self.failIds = failIds
    }

    func setFailIds(_ ids: Set<String>) {
        failIds = ids
    }

    func index(entryId: String, type: String, dayIndex: Int, wordCount: Int, chunks: [String]) async throws {
        if failIds.contains(entryId) {
            throw NSError(domain: "BackfillTest", code: 500, userInfo: [NSLocalizedDescriptionKey: "transient error"])
        }
        indexedIds.append(entryId)
    }

    func search(query: String, topK: Int) async throws -> [ChunkRef] { [] }
    func delete(entryId: String) async throws {}
}

@MainActor
private final class UnconfirmedJournalRepository: JournalRepository {
    private let base: MockJournalRepository
    var isFromServer: Bool
    var shouldThrow: Bool

    init(entries: [JournalEntry], isFromServer: Bool, shouldThrow: Bool = false) {
        self.base = MockJournalRepository(entries: entries)
        self.isFromServer = isFromServer
        self.shouldThrow = shouldThrow
    }

    func recentEntries(limit: Int) -> AsyncStream<[JournalEntry]> { base.recentEntries(limit: limit) }
    func entries(after: Date?, limit: Int) async throws -> [JournalEntry] { try await base.entries(after: after, limit: limit) }
    func entriesToday(timezone: TimeZone) -> AsyncStream<[JournalEntry]> { base.entriesToday(timezone: timezone) }
    func fetchAllEntries() async throws -> [JournalEntry] { try await base.fetchAllEntries() }
    func fetchAllEntriesWithSource() async throws -> (entries: [JournalEntry], isFromServer: Bool) {
        if shouldThrow {
            throw NSError(domain: "BackfillTest", code: 503, userInfo: [NSLocalizedDescriptionKey: "offline"])
        }
        return (try await base.fetchAllEntries(), isFromServer)
    }
    func entry(id: String) -> AsyncStream<JournalEntry?> { base.entry(id: id) }
    func countEntries(on date: Date, excluding draftId: String) async throws -> Int { try await base.countEntries(on: date, excluding: draftId) }
    func save(_ entry: JournalEntry) async throws { try await base.save(entry) }
    func updateContent(id: String, content: String, wordCount: Int, contentEditedAt: Date, appendedMedia: [MediaItem]) async throws {
        try await base.updateContent(id: id, content: content, wordCount: wordCount, contentEditedAt: contentEditedAt, appendedMedia: appendedMedia)
    }
    func applyEntryEdit(id: String, title: String, content: String, wordCount: Int, contentEditedAt: Date?, edit: EditRecord) async throws {
        try await base.applyEntryEdit(id: id, title: title, content: content, wordCount: wordCount, contentEditedAt: contentEditedAt, edit: edit)
    }
    func updateAIFields(id: String, title: String?, summary: AIGeneration?, insights: AIGeneration?, prompts: AIPrompts?) async throws {
        try await base.updateAIFields(id: id, title: title, summary: summary, insights: insights, prompts: prompts)
    }
    func updateCognitiveMap(id: String, map: CognitiveMapGeneration) async throws { try await base.updateCognitiveMap(id: id, map: map) }
    func setExcludeFromShare(entryId: String, value: Bool) async throws { try await base.setExcludeFromShare(entryId: entryId, value: value) }
    func delete(id: String) async throws { try await base.delete(id: id) }
}

@MainActor
final class ServerBackfillLatchTests: XCTestCase {

    private var savedAiModel1: Bool = true
    private var suiteName: String = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        savedAiModel1 = DevFlags.aiModel1
        DevFlags.aiModel1 = true
        suiteName = "ServerBackfillLatchTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        DevFlags.aiModel1 = savedAiModel1
        super.tearDown()
    }

    private func makeService(journals: JournalRepository, rag: RagServing) -> ProxyAIService {
        let api = ProxyAPIClient(
            baseURL: URL(string: "https://example.test")!,
            tokenProvider: BackfillStubTokenProvider(),
            session: URLSession(configuration: .ephemeral)
        )
        return ProxyAIService(
            api: api,
            journals: journals,
            coordinator: ServerSemanticIndex(rag: rag)
        )
    }

    func testWarmSemanticIndexUsesV2LatchAndRunsOnce() async {
        XCTAssertEqual(ProxyAIService.serverBackfillDoneKey, "ll-server-rag-backfilled-v2")
        // Simulate an existing install that already completed v1.
        defaults.set(true, forKey: "ll-server-rag-backfilled-v1")

        let entries = [
            JournalEntry(id: "e1", userId: "u1", type: .text, title: "One", content: "First entry"),
            JournalEntry(id: "e2", userId: "u1", type: .text, title: "Two", content: "Second entry"),
        ]
        let rag = FlakyRag()
        let service = makeService(journals: MockJournalRepository(entries: entries), rag: rag)

        await service.warmSemanticIndex(defaults: defaults)

        let indexedAfterFirst = await rag.indexedIds
        XCTAssertEqual(indexedAfterFirst.count, 2)
        XCTAssertEqual(Set(indexedAfterFirst), Set(["e1", "e2"]))
        XCTAssertTrue(defaults.bool(forKey: ProxyAIService.serverBackfillDoneKey))
        XCTAssertNil(defaults.object(forKey: ProxyAIService.serverBackfillProgressKey))

        // Second run must be a no-op.
        await service.warmSemanticIndex(defaults: defaults)
        let indexedAfterSecond = await rag.indexedIds
        XCTAssertEqual(indexedAfterSecond, indexedAfterFirst)
    }

    func testWarmSemanticIndexDefersWhenListIsUnconfirmedOrFetchThrows() async {
        let rag = FlakyRag()
        let unconfirmed = UnconfirmedJournalRepository(entries: [], isFromServer: false)
        let service = makeService(journals: unconfirmed, rag: rag)

        await service.warmSemanticIndex(defaults: defaults)
        XCTAssertFalse(defaults.bool(forKey: ProxyAIService.serverBackfillDoneKey))

        unconfirmed.isFromServer = true
        unconfirmed.shouldThrow = true
        await service.warmSemanticIndex(defaults: defaults)
        XCTAssertFalse(defaults.bool(forKey: ProxyAIService.serverBackfillDoneKey))
    }

    func testWarmSemanticIndexSkipsFailuresAndResumesOnlyRemaining() async {
        let entries = [
            JournalEntry(id: "e1", userId: "u1", type: .text, title: "One", content: "First entry"),
            JournalEntry(id: "e2", userId: "u1", type: .text, title: "Two", content: "Second entry"),
            JournalEntry(id: "e3", userId: "u1", type: .text, title: "Three", content: "Third entry"),
        ]
        let rag = FlakyRag(failIds: ["e2"])
        let service = makeService(journals: MockJournalRepository(entries: entries), rag: rag)

        await service.warmSemanticIndex(defaults: defaults)

        let firstPass = await rag.indexedIds
        XCTAssertEqual(firstPass.count, 2)
        XCTAssertEqual(Set(firstPass), Set(["e1", "e3"]))
        XCTAssertFalse(defaults.bool(forKey: ProxyAIService.serverBackfillDoneKey))
        XCTAssertEqual(
            Set(defaults.stringArray(forKey: ProxyAIService.serverBackfillProgressKey) ?? []),
            Set(["e1", "e3"])
        )

        // Next launch: e2 succeeds, e1 and e3 are not re-shipped.
        await rag.setFailIds([])
        await service.warmSemanticIndex(defaults: defaults)

        let secondPass = await rag.indexedIds
        XCTAssertEqual(secondPass, firstPass + ["e2"])
        XCTAssertTrue(defaults.bool(forKey: ProxyAIService.serverBackfillDoneKey))
        XCTAssertNil(defaults.object(forKey: ProxyAIService.serverBackfillProgressKey))
    }
}
