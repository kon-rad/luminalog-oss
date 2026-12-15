import XCTest
@testable import LuminaLog

/// Journal repository that fails the test if anything reads the whole library,
/// and records which ids were fetched by reference.
@MainActor
final class NoLibraryScanJournalRepository: JournalRepository {
    private let base: MockJournalRepository
    private(set) var fetchedIdBatches: [[String]] = []
    private(set) var fullLibraryReads = 0
    var failBatchFetch = false
    var onBatchFetch: (() -> Void)?

    init(entries: [JournalEntry]) {
        base = MockJournalRepository(entries: entries)
    }

    func fetchAllEntries() async throws -> [JournalEntry] {
        fullLibraryReads += 1
        XCTFail("search and conversation turns must not call fetchAllEntries")
        return []
    }
    func fetchAllEntriesWithSource() async throws -> (entries: [JournalEntry], isFromServer: Bool) {
        fullLibraryReads += 1
        XCTFail("search and conversation turns must not call fetchAllEntriesWithSource")
        return ([], false)
    }
    func fetchEntries(ids: [String]) async throws -> [JournalEntry] {
        fetchedIdBatches.append(ids)
        onBatchFetch?()
        if failBatchFetch { throw URLError(.notConnectedToInternet) }
        return try await base.fetchEntries(ids: ids)
    }

    func recentEntries(limit: Int) -> AsyncStream<[JournalEntry]> { base.recentEntries(limit: limit) }
    func entries(after: Date?, limit: Int) async throws -> [JournalEntry] { try await base.entries(after: after, limit: limit) }
    func entriesToday(timezone: TimeZone) -> AsyncStream<[JournalEntry]> { base.entriesToday(timezone: timezone) }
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

/// Search index stand-in that records requests and returns a canned response.
final class RecordingSearchIndex: SemanticIndexCoordinating, @unchecked Sendable {
    var response = RagSearchResponse(hits: [])
    var error: Error?
    private(set) var requests: [RagSearchRequest] = []

    func indexEntry(id: String, text: String, createdAt: Date) async throws {}
    func removeEntry(id: String) async throws {}
    func backfill(_ entries: [(id: String, text: String, createdAt: Date)]) async throws {}
    func search(query: String, k: Int) async throws -> [String] {
        try await searchChunks(RagSearchRequest(query: query, topK: k)).hits.map(\.entryId)
    }
    func searchChunks(_ request: RagSearchRequest) async throws -> RagSearchResponse {
        requests.append(request)
        if let error { throw error }
        return response
    }
}

private final class SearchStubTokenProvider: TokenProvider {
    func idToken(forceRefresh: Bool) async throws -> String { "test-token" }
}

private struct RagBodyAPI: RagAPI {
    let json: String
    let onBody: @Sendable (Data) -> Void
    func put<B: Encodable>(path: String, body: B) async throws {}
    func post<T: Decodable, B: Encodable>(path: String, body: B) async throws -> T {
        onBody(try JSONEncoder().encode(body))
        return try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }
    func delete(path: String) async throws {}
}

// MARK: - Wire contract

final class RagSearchContractTests: XCTestCase {

    func testOldServerResponseDecodesWithAvailabilityUnreported() async throws {
        let api = RagBodyAPI(json: #"{"hits":[{"entryId":"e1","chunkIndex":2,"score":0.8}]}"#, onBody: { _ in })
        let response = try await RagService(api: api).search(RagSearchRequest(query: "q", topK: 50, scope: .journal))
        XCTAssertEqual(response.hits, [ChunkRef(entryId: "e1", chunkIndex: 2, score: 0.8)])
        XCTAssertNil(response.available)
        XCTAssertNil(response.indexComplete)
    }

    func testNewFieldsDecodeAndMalformedHitsAreSkipped() async throws {
        let json = #"""
        {"hits":[{"entryId":"e1","chunkIndex":0,"score":0.9,"revision":7},
                 {"entryId":"e2","chunkIndex":"bad","score":0.8},
                 {"chunkIndex":1,"score":0.7},
                 {"entryId":"e3","chunkIndex":1,"score":0.6,"revision":"r2"}],
         "available":false,"indexComplete":false}
        """#
        let response = try await RagService(api: RagBodyAPI(json: json, onBody: { _ in }))
            .search(RagSearchRequest(query: "q", topK: 5))
        XCTAssertEqual(response.hits.map(\.entryId), ["e1", "e3"])
        XCTAssertEqual(response.hits.map(\.revision), ["7", "r2"])
        XCTAssertEqual(response.available, false)
        XCTAssertEqual(response.indexComplete, false)
    }

    func testRequestBodyCarriesScopeAndExcludedThreadOnlyWhenSet() async throws {
        let captured = Captured()
        let api = RagBodyAPI(json: #"{"hits":[]}"#, onBody: { captured.bodies.append($0) })
        let service = RagService(api: api)
        _ = try await service.search(RagSearchRequest(query: "walks", topK: 5, scope: .conversation, excludeThreadId: "t1"))
        _ = try await service.search(query: "plain", topK: 8)
        let scoped = try XCTUnwrap(JSONSerialization.jsonObject(with: captured.bodies[0]) as? [String: Any])
        XCTAssertEqual(scoped["queryText"] as? String, "walks")
        XCTAssertEqual(scoped["topK"] as? Int, 5)
        XCTAssertEqual(scoped["scope"] as? String, "conversation")
        XCTAssertEqual(scoped["excludeThreadId"] as? String, "t1")
        let plain = try XCTUnwrap(JSONSerialization.jsonObject(with: captured.bodies[1]) as? [String: Any])
        XCTAssertEqual(Set(plain.keys), ["queryText", "topK"])
    }

    private final class Captured: @unchecked Sendable { var bodies: [Data] = [] }
}

// MARK: - Journal search through the proxy service

@MainActor
final class JournalSearchServiceTests: XCTestCase {

    private var savedFlag = false

    override func setUp() {
        super.setUp()
        savedFlag = DevFlags.aiModel1
        DevFlags.aiModel1 = true
    }

    override func tearDown() {
        DevFlags.aiModel1 = savedFlag
        super.tearDown()
    }

    private func makeService(
        entries: [JournalEntry], index: RecordingSearchIndex
    ) -> (ProxyAIService, NoLibraryScanJournalRepository) {
        let journals = NoLibraryScanJournalRepository(entries: entries)
        let api = ProxyAPIClient(baseURL: URL(string: "https://example.invalid")!, tokenProvider: SearchStubTokenProvider())
        let service = ProxyAIService(
            api: api, journals: journals, profiles: MockProfileRepository(),
            chats: MockChatRepository(chats: [], messages: [:]), coordinator: index
        )
        service.accountProvider = { "owner" }
        return (service, journals)
    }

    private func entry(_ id: String, _ content: String, user: String = "owner") -> JournalEntry {
        JournalEntry(id: id, userId: user, type: .text, title: "Title \(id)", content: content)
    }

    func testSearchSendsJournalScopeAndFetchesOnlyReferencedEntries() async throws {
        let index = RecordingSearchIndex()
        index.response = RagSearchResponse(hits: [
            ChunkRef(entryId: "b", chunkIndex: 0, score: 0.9),
            ChunkRef(entryId: "a", chunkIndex: 0, score: 0.4),
        ])
        let (service, journals) = makeService(
            entries: [entry("a", "Planted tomatoes."), entry("b", "Long walk by the river."), entry("c", "Unrelated.")],
            index: index
        )
        let outcome = try await service.searchJournal(query: "  strolling near water ")
        XCTAssertEqual(index.requests, [RagSearchRequest(query: "strolling near water", topK: 50, scope: .journal)])
        XCTAssertEqual(journals.fetchedIdBatches, [["b", "a"]])
        XCTAssertEqual(journals.fullLibraryReads, 0)
        XCTAssertEqual(outcome.results.map(\.journalId), ["b", "a"])
        XCTAssertEqual(outcome.results.first?.snippet, "Long walk by the river.")
        XCTAssertTrue(outcome.indexComplete)
    }

    func testResultsAreDedupedToBestChunkPerEntryAndRanked() async throws {
        let long = String(repeating: "Packing materials for the move. ", count: 60) + "The violin is named Lark."
        let chunks = JournalChunker.chunks(of: long)
        XCTAssertGreaterThan(chunks.count, 1)
        let last = chunks.count - 1
        let index = RecordingSearchIndex()
        index.response = RagSearchResponse(hits: [
            ChunkRef(entryId: "a", chunkIndex: 0, score: 0.5),
            ChunkRef(entryId: "b", chunkIndex: 0, score: 0.7),
            ChunkRef(entryId: "a", chunkIndex: last, score: 0.95),
        ])
        let (service, _) = makeService(entries: [entry("a", long), entry("b", "Short note.")], index: index)
        let outcome = try await service.searchJournal(query: "instrument name")
        XCTAssertEqual(outcome.results.map(\.journalId), ["a", "b"])
        XCTAssertEqual(outcome.results.map(\.score), [0.95, 0.7])
        let expected = chunks[last].trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(expected.hasPrefix(String(try XCTUnwrap(outcome.results.first).snippet.dropLast())))
    }

    func testUnresolvableStaleForeignAndConversationHitsAreSkipped() async throws {
        let index = RecordingSearchIndex()
        index.response = RagSearchResponse(hits: [
            ChunkRef(entryId: "deleted", chunkIndex: 0, score: 0.99),
            ChunkRef(entryId: "chat:thread-1", chunkIndex: 0, score: 0.98),
            ChunkRef(entryId: "foreign", chunkIndex: 0, score: 0.97),
            ChunkRef(entryId: "stale", chunkIndex: 9, score: 0.96),
            ChunkRef(entryId: "good", chunkIndex: 0, score: 0.2),
        ])
        let (service, journals) = makeService(
            entries: [entry("foreign", "Someone else.", user: "other"), entry("stale", "Edited and now short."), entry("good", "Kept.")],
            index: index
        )
        let outcome = try await service.searchJournal(query: "anything")
        XCTAssertEqual(outcome.results.map(\.journalId), ["good"])
        XCTAssertEqual(journals.fetchedIdBatches, [["deleted", "foreign", "stale", "good"]])
    }

    func testNoHitsIsAnEmptyOutcomeAndNeverRecentEntries() async throws {
        let index = RecordingSearchIndex()
        let (service, journals) = makeService(entries: [entry("a", "Recent entry.")], index: index)
        let outcome = try await service.searchJournal(query: "nothing like this")
        XCTAssertEqual(outcome, JournalSearchOutcome(results: [], indexComplete: true))
        XCTAssertTrue(journals.fetchedIdBatches.isEmpty)
    }

    func testAvailableFalseIsUnavailableNotEmpty() async {
        let index = RecordingSearchIndex()
        index.response = RagSearchResponse(hits: [], available: false)
        let (service, _) = makeService(entries: [entry("a", "Recent entry.")], index: index)
        await assertSearchThrows(service, .unavailable)
    }

    func testNetworkErrorAndFailedEntryReadAreUnavailable() async {
        let index = RecordingSearchIndex()
        index.error = URLError(.notConnectedToInternet)
        let (service, journals) = makeService(entries: [entry("a", "Text.")], index: index)
        await assertSearchThrows(service, .unavailable)

        index.error = nil
        index.response = RagSearchResponse(hits: [ChunkRef(entryId: "a", chunkIndex: 0, score: 0.5)])
        journals.failBatchFetch = true
        await assertSearchThrows(service, .unavailable)
    }

    func testIndexIncompleteIsReportedWithResults() async throws {
        let index = RecordingSearchIndex()
        index.response = RagSearchResponse(
            hits: [ChunkRef(entryId: "a", chunkIndex: 0, score: 0.5)], available: true, indexComplete: false
        )
        let (service, _) = makeService(entries: [entry("a", "Text.")], index: index)
        let outcome = try await service.searchJournal(query: "text")
        XCTAssertEqual(outcome.results.count, 1)
        XCTAssertFalse(outcome.indexComplete)
    }

    func testPlanAndConsentRefusalsAreReportedAsRestrictions() async {
        let index = RecordingSearchIndex()
        let (service, _) = makeService(entries: [], index: index)
        index.error = ProxyAPIError.httpError(statusCode: 402, body: #"{"error":"pro_required"}"#)
        await assertSearchThrows(service, .planRequired)
        index.error = ProxyAPIError.httpError(statusCode: 403, body: #"{"error":"AI data-sharing consent required"}"#)
        await assertSearchThrows(service, .consentRequired)
        index.error = ProxyAPIError.httpError(statusCode: 403, body: #"{"error":"forbidden"}"#)
        await assertSearchThrows(service, .restricted)
    }

    func testConsentOffSendsNothing() async {
        let index = RecordingSearchIndex()
        let (service, journals) = makeService(entries: [entry("a", "Text.")], index: index)
        service.aiConsentGuard = { false }
        await assertSearchThrows(service, .consentRequired)
        XCTAssertTrue(index.requests.isEmpty)
        XCTAssertTrue(journals.fetchedIdBatches.isEmpty)
    }

    func testAccountChangeDuringEntryReadDiscardsResults() async {
        let index = RecordingSearchIndex()
        index.response = RagSearchResponse(hits: [ChunkRef(entryId: "a", chunkIndex: 0, score: 0.5)])
        let (service, journals) = makeService(entries: [entry("a", "Text.")], index: index)
        var account = "owner"
        service.accountProvider = { account }
        journals.onBatchFetch = { account = "someone-else" }
        await assertSearchThrows(service, .accountChanged)
    }

    private func assertSearchThrows(
        _ service: ProxyAIService, _ expected: JournalSearchError, line: UInt = #line
    ) async {
        do {
            let outcome = try await service.searchJournal(query: "query")
            XCTFail("expected \(expected), got \(outcome)", line: line)
        } catch {
            XCTAssertEqual(error as? JournalSearchError, expected, line: line)
        }
    }
}

// MARK: - Search view model

@MainActor
private final class ScriptedSearchAI: AIService {
    var account: String? = "owner"
    var handler: (String) async throws -> JournalSearchOutcome = { _ in JournalSearchOutcome(results: []) }
    private(set) var queries: [String] = []

    var signedInAccountID: String? { account }
    func searchJournal(query: String) async throws -> JournalSearchOutcome {
        queries.append(query)
        return try await handler(query)
    }

    func generateSummary(journalId: String) async throws -> AIGeneration { throw AIServiceError.unavailable }
    func generateInsights(journalId: String) async throws -> AIGeneration { throw AIServiceError.unavailable }
    func generatePrompts(journalId: String) async throws -> [String] { [] }
    func dailyPrompt() async throws -> [DailyPromptItem] { [] }
    func streamChatReply(chatId: String, message: String) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func requestIndex(journalId: String) async {}
    func transcribeJournal(journalId: String) async throws {}
    func transcribeClip(audio: Data, contentType: String) async throws -> String { "" }
    func relatedEntries(journalId: String, limit: Int) async throws -> [RelatedEntry] { [] }
    func journalGraph() async throws -> JournalGraph { JournalGraph(nodes: [], links: []) }
    func deleteEntry(journalId: String) async throws {}
    func generateDailyReport(date: String?, force: Bool) async throws -> DailyInsightsReport { throw AIServiceError.unavailable }
}

/// Lets a test hold a search open and finish it later.
@MainActor
private final class Gate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false
    func wait() async {
        if opened { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func open() {
        opened = true
        continuation?.resume()
        continuation = nil
    }
}

@MainActor
final class SearchViewModelTests: XCTestCase {

    private func result(_ id: String, type: JournalType = .text) -> SearchResult {
        SearchResult(journalId: id, title: id, type: type, date: "2026-01-02", snippet: "snippet \(id)", score: 0.5)
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<2000 where !condition() { await Task.yield() }
        XCTAssertTrue(condition())
    }

    func testResultsEmptyAndIncompleteStates() async {
        let ai = ScriptedSearchAI()
        let model = SearchViewModel(ai: ai)
        let hit = result("a")

        ai.handler = { _ in JournalSearchOutcome(results: [hit], indexComplete: false) }
        model.query = " river "
        await model.search()
        XCTAssertEqual(ai.queries, ["river"])
        XCTAssertEqual(model.state, .results([hit], mayBeIncomplete: true))

        ai.handler = { _ in JournalSearchOutcome(results: []) }
        model.query = "mountain"
        XCTAssertEqual(model.state, .idle, "editing the query retires the old results")
        await model.search()
        XCTAssertEqual(model.state, .empty(mayBeIncomplete: false))
    }

    func testUnavailableIsDistinctFromEmptyAndRetryRecovers() async {
        let ai = ScriptedSearchAI()
        let model = SearchViewModel(ai: ai)
        model.query = "river"

        ai.handler = { _ in throw JournalSearchError.unavailable }
        await model.search()
        XCTAssertEqual(model.state, .unavailable)

        ai.handler = { _ in throw URLError(.timedOut) }
        await model.search()
        XCTAssertEqual(model.state, .unavailable)

        let hit = result("a")
        ai.handler = { _ in JournalSearchOutcome(results: [hit]) }
        await model.search()
        XCTAssertEqual(model.state, .results([hit], mayBeIncomplete: false))
    }

    func testRestrictionsAreExplained() async {
        let ai = ScriptedSearchAI()
        let model = SearchViewModel(ai: ai)
        model.query = "river"
        let cases: [(JournalSearchError, SearchViewModel.Restriction)] = [
            (.consentRequired, .consent), (.planRequired, .plan), (.restricted, .access),
        ]
        for (error, restriction) in cases {
            ai.handler = { _ in throw error }
            await model.search()
            XCTAssertEqual(model.state, .restricted(restriction))
        }
    }

    func testSupersededQueryResponseIsIgnored() async {
        let ai = ScriptedSearchAI()
        let model = SearchViewModel(ai: ai)
        let gate = Gate()
        let slow = result("slow")
        let fast = result("fast")
        ai.handler = { query in
            if query == "first" {
                await gate.wait()
                return JournalSearchOutcome(results: [slow])
            }
            return JournalSearchOutcome(results: [fast])
        }

        model.query = "first"
        let first = Task { await model.search() }
        await waitUntil { ai.queries == ["first"] }

        model.query = "second"
        await model.search()
        XCTAssertEqual(model.state, .results([fast], mayBeIncomplete: false))

        gate.open()
        await first.value
        XCTAssertEqual(model.state, .results([fast], mayBeIncomplete: false), "the late response must not replace newer results")
    }

    func testEditingTheQueryDiscardsAnInFlightResponse() async {
        let ai = ScriptedSearchAI()
        let model = SearchViewModel(ai: ai)
        let gate = Gate()
        let late = result("late")
        ai.handler = { _ in
            await gate.wait()
            return JournalSearchOutcome(results: [late])
        }
        model.query = "first"
        let pending = Task { await model.search() }
        await waitUntil { ai.queries.count == 1 }
        model.query = ""
        gate.open()
        await pending.value
        XCTAssertEqual(model.state, .idle)
    }

    func testAccountChangeMidFlightDiscardsResults() async {
        let ai = ScriptedSearchAI()
        let model = SearchViewModel(ai: ai)
        let gate = Gate()
        let hit = result("a")
        ai.handler = { _ in
            await gate.wait()
            return JournalSearchOutcome(results: [hit])
        }
        model.query = "river"
        let pending = Task { await model.search() }
        await waitUntil { ai.queries.count == 1 }
        ai.account = "someone-else"
        gate.open()
        await pending.value
        XCTAssertEqual(model.state, .idle, "results fetched for the previous account must not be shown")
        XCTAssertTrue(model.visibleResults.isEmpty)
    }

    func testShownResultsAreDroppedWhenTheAccountChangesLater() async {
        let ai = ScriptedSearchAI()
        let model = SearchViewModel(ai: ai)
        let hit = result("a")
        ai.handler = { _ in JournalSearchOutcome(results: [hit]) }
        model.query = "river"
        await model.search()
        XCTAssertEqual(model.visibleResults, [hit])

        model.discardResultsIfAccountChanged()
        XCTAssertEqual(model.visibleResults, [hit])

        ai.account = nil
        model.discardResultsIfAccountChanged()
        XCTAssertEqual(model.state, .idle)
    }

    func testTypeFilterNarrowsResultsWithoutReordering() async {
        let ai = ScriptedSearchAI()
        let model = SearchViewModel(ai: ai)
        let all = [result("a"), result("b", type: .voice), result("c")]
        ai.handler = { _ in JournalSearchOutcome(results: all) }
        model.query = "river"
        await model.search()
        XCTAssertEqual(model.availableTypes, [.text, .voice])
        model.typeFilter = .text
        XCTAssertEqual(model.visibleResults.map(\.journalId), ["a", "c"])
        model.typeFilter = nil
        XCTAssertEqual(model.visibleResults, all)
    }
}

// MARK: - Conversation retrieval

@MainActor
final class ConversationRetrievalTests: XCTestCase {

    private var savedFlag = false

    override func setUp() {
        super.setUp()
        savedFlag = DevFlags.aiModel1
        DevFlags.aiModel1 = true
    }

    override func tearDown() {
        DevFlags.aiModel1 = savedFlag
        super.tearDown()
    }

    private func makeService(
        journals: NoLibraryScanJournalRepository, chats: MockChatRepository, index: RecordingSearchIndex?
    ) -> ProxyAIService {
        ProxyAIService(
            api: ProxyAPIClient(baseURL: URL(string: "https://example.invalid")!, tokenProvider: SearchStubTokenProvider()),
            journals: journals, profiles: MockProfileRepository(), chats: chats, coordinator: index
        )
    }

    /// An entry older than the bounded recent page, so only a hit can surface it.
    private func oldEntries(count: Int) -> [JournalEntry] {
        (0..<count).map { offset in
            JournalEntry(id: "recent-\(offset)", userId: "owner", type: .text, title: "Recent \(offset)",
                         createdAt: Date(timeIntervalSinceNow: -Double(offset + 1) * 3600), content: "Routine note \(offset).")
        }
    }

    func testTurnSendsConversationScopeAndResolvesOnlyReferencedItems() async throws {
        let deep = JournalEntry(id: "deep", userId: "owner", type: .text, title: "Workshop",
                                createdAt: Date(timeIntervalSinceNow: -400 * 86_400), content: "The violin is named Lark.")
        let journals = NoLibraryScanJournalRepository(entries: oldEntries(count: 40) + [deep])
        let current = Chat(userId: "owner")
        let earlier = Chat(userId: "owner", title: "Bench talk")
        let past = ChatMessage(role: .user, text: "The bridge is carved from maple.")
        let chats = MockChatRepository(chats: [current, earlier], messages: [earlier.id: [past]])
        let index = RecordingSearchIndex()
        index.response = RagSearchResponse(hits: [
            ChunkRef(entryId: "deep", chunkIndex: 0, score: 0.9),
            ChunkRef(entryId: IndexingChatRepository.vectorId(for: earlier.id), chunkIndex: 0, score: 0.8),
            ChunkRef(entryId: IndexingChatRepository.vectorId(for: current.id), chunkIndex: 0, score: 0.7),
            ChunkRef(entryId: "gone", chunkIndex: 0, score: 0.6),
        ])
        let service = makeService(journals: journals, chats: chats, index: index)

        let context = try await service.hostedConversationContext(
            for: current, message: "What did I call the instrument?", history: [], interview: false
        )

        XCTAssertEqual(index.requests.count, 1)
        XCTAssertEqual(index.requests.first?.scope, .conversation)
        XCTAssertEqual(index.requests.first?.topK, 5)
        XCTAssertEqual(index.requests.first?.excludeThreadId, current.id)
        XCTAssertEqual(journals.fullLibraryReads, 0)
        XCTAssertEqual(journals.fetchedIdBatches, [["deep", "gone"]])
        let rag = try XCTUnwrap(context?.ragContext)
        XCTAssertTrue(rag.contains("named Lark"))
        XCTAssertTrue(rag.contains("carved from maple"))
        XCTAssertFalse(rag.contains("Routine note"))
    }

    func testFailedSearchOmitsPassagesWithoutLocalMatching() async throws {
        let matching = JournalEntry(id: "m", userId: "owner", type: .text, title: "Violin",
                                    createdAt: Date(timeIntervalSinceNow: -86_400), content: "The violin is named Lark.")
        let journals = NoLibraryScanJournalRepository(entries: [matching])
        let chat = Chat(userId: "owner")
        let chats = MockChatRepository(chats: [chat], messages: [:])

        let failing = RecordingSearchIndex()
        failing.error = URLError(.notConnectedToInternet)
        var context = try await makeService(journals: journals, chats: chats, index: failing)
            .hostedConversationContext(for: chat, message: "violin", history: [], interview: false)
        XCTAssertEqual(context?.ragContext, "")

        let down = RecordingSearchIndex()
        down.response = RagSearchResponse(hits: [ChunkRef(entryId: "m", chunkIndex: 0, score: 0.9)], available: false)
        context = try await makeService(journals: journals, chats: chats, index: down)
            .hostedConversationContext(for: chat, message: "violin", history: [], interview: false)
        XCTAssertEqual(context?.ragContext, "")

        context = try await makeService(journals: journals, chats: chats, index: nil)
            .hostedConversationContext(for: chat, message: "violin", history: [], interview: false)
        XCTAssertEqual(context?.ragContext, "")
        XCTAssertEqual(journals.fullLibraryReads, 0)
    }

    func testConsentOffStopsTheTurnBeforeAnyQueryIsSent() async {
        let journals = NoLibraryScanJournalRepository(entries: [])
        let chat = Chat(userId: "owner")
        let index = RecordingSearchIndex()
        let service = makeService(journals: journals, chats: MockChatRepository(chats: [chat], messages: [:]), index: index)
        service.aiConsentGuard = { false }
        do {
            _ = try await service.hostedConversationContext(for: chat, message: "violin", history: [], interview: false)
            XCTFail("a turn without consent must not assemble hosted context")
        } catch {}
        XCTAssertTrue(index.requests.isEmpty)
    }

    func testFocalEntryOutsideTheRecentPageIsReadById() async throws {
        let focal = JournalEntry(id: "focal", userId: "owner", type: .text, title: "Old page",
                                 createdAt: Date(timeIntervalSinceNow: -900 * 86_400), content: "An old focal entry.")
        let journals = NoLibraryScanJournalRepository(entries: oldEntries(count: 40) + [focal])
        let chat = Chat(userId: "owner", kind: .text, journalId: focal.id)
        let service = makeService(journals: journals, chats: MockChatRepository(chats: [chat], messages: [:]),
                                  index: RecordingSearchIndex())
        let context = try await service.hostedConversationContext(for: chat, message: nil, history: [], interview: false)
        XCTAssertEqual(context?.focalEntry, focal.content)
        XCTAssertEqual(journals.fetchedIdBatches, [["focal"]])
        XCTAssertEqual(journals.fullLibraryReads, 0)
    }

    func testInterviewTurnSendsNoRetrievalQuery() async throws {
        let journals = NoLibraryScanJournalRepository(entries: oldEntries(count: 3))
        let chat = Chat(userId: "owner")
        let index = RecordingSearchIndex()
        let service = makeService(journals: journals, chats: MockChatRepository(chats: [chat], messages: [:]), index: index)
        let context = try await service.hostedConversationContext(for: chat, message: "hello", history: [], interview: true)
        XCTAssertEqual(context?.ragContext, "")
        XCTAssertTrue(index.requests.isEmpty)
    }
}
