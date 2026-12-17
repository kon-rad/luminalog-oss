import XCTest
@testable import LuminaLog

final class JournalListViewModelTests: XCTestCase {

    /// `JournalRepository` whose paged `entries` call fails until
    /// `pagesShouldFail` is cleared; streams stay silent (per protocol).
    @MainActor
    private final class FailingJournalRepository: JournalRepository {
        struct PageError: Error {}

        var pagesShouldFail = true
        var pageDelayNanos: UInt64 = 0
        var pageCallCount = 0
        var seed: [JournalEntry]

        init(seed: [JournalEntry] = MockData.journalEntries) {
            self.seed = seed
        }

        func recentEntries(limit: Int) -> AsyncStream<[JournalEntry]> {
            AsyncStream { _ in } // silent, like an erroring listener
        }

        func entriesToday(timezone: TimeZone) -> AsyncStream<[JournalEntry]> {
            AsyncStream { $0.finish() }
        }

        func entries(after: Date?, limit: Int) async throws -> [JournalEntry] {
            pageCallCount += 1
            if pageDelayNanos > 0 { try await Task.sleep(nanoseconds: pageDelayNanos) }
            if pagesShouldFail { throw PageError() }
            let sorted = seed.sorted { $0.createdAt > $1.createdAt }
            let filtered = after.map { date in sorted.filter { $0.createdAt < date } } ?? sorted
            return Array(filtered.prefix(limit))
        }

        func fetchAllEntries() async throws -> [JournalEntry] {
            seed.sorted { $0.createdAt > $1.createdAt }
        }

        func entry(id: String) -> AsyncStream<JournalEntry?> {
            AsyncStream { $0.finish() }
        }

        func save(_ entry: JournalEntry) async throws {}
        func updateAIFields(
            id: String,
            title: String?,
            summary: AIGeneration?,
            insights: AIGeneration?,
            prompts: AIPrompts?
        ) async throws {}
        func updateCognitiveMap(id: String, map: CognitiveMapGeneration) async throws {}
        func updateContent(id: String, content: String, wordCount: Int, contentEditedAt: Date, appendedMedia: [MediaItem]) async throws {}
        func applyEntryEdit(id: String, title: String, content: String, wordCount: Int, contentEditedAt: Date?, edit: EditRecord) async throws {}
        func delete(id: String) async throws {}
        func setExcludeFromShare(entryId: String, value: Bool) async throws {}
        func countEntries(on date: Date, excluding draftId: String) async throws -> Int { 0 }
    }

    @MainActor
    private func makeViewModel(
        entries: [JournalEntry] = MockData.journalEntries,
        pageSize: Int = 20
    ) -> JournalListViewModel {
        JournalListViewModel(
            journals: MockJournalRepository(entries: entries),
            pageSize: pageSize
        )
    }

    // MARK: - Type filter

    @MainActor
    func testTypeFilterShowsOnlyMatchingEntries() async {
        let viewModel = makeViewModel()
        await viewModel.start()

        XCTAssertEqual(viewModel.filter, .all)
        XCTAssertEqual(viewModel.displayedEntries.count, viewModel.entries.count)

        viewModel.filter = .type(.voice)
        XCTAssertFalse(viewModel.displayedEntries.isEmpty, "Seed data contains voice entries")
        XCTAssertTrue(viewModel.displayedEntries.allSatisfy { $0.type == .voice })

        let expectedVoiceCount = MockData.journalEntries.filter { $0.type == .voice }.count
        XCTAssertEqual(viewModel.displayedEntries.count, expectedVoiceCount)
    }

    // Client-side `searchText` was removed when search moved server-side
    // (ADR-0020: keyword/semantic search via AIService). The obsolete
    // searchText tests were dropped with it.

    // MARK: - Pagination

    @MainActor
    func testSelectingFilterFetchesPastUnmatchedPages() async {
        let repository = FailingJournalRepository()
        repository.pagesShouldFail = false
        let viewModel = JournalListViewModel(journals: repository, pageSize: 1)
        await viewModel.start()

        repository.pageDelayNanos = 50_000_000
        let selection = Task { await viewModel.selectFilter(.type(.image)) }
        try? await Task.sleep(nanoseconds: 10_000_000)
        XCTAssertTrue(viewModel.isLoadingFilter)
        XCTAssertFalse(viewModel.isFilteredEmpty)

        await selection.value
        XCTAssertFalse(viewModel.isLoadingFilter)
        XCTAssertTrue(viewModel.displayedEntries.allSatisfy { $0.type == .image })
        XCTAssertFalse(viewModel.displayedEntries.isEmpty,
                       "A matching entry beyond the first page must be found")
        XCTAssertGreaterThan(repository.pageCallCount, 2,
                             "Selecting a filter must start a new read and pass unmatched pages")
    }

    @MainActor
    func testNoMatchesRequiresExhaustingFilteredRead() async {
        let textEntries = MockData.journalEntries.filter { $0.type == .text }
        let viewModel = makeViewModel(entries: textEntries, pageSize: 2)
        await viewModel.start()

        await viewModel.selectFilter(.type(.image))

        XCTAssertTrue(viewModel.isFilteredEmpty)
        XCTAssertFalse(viewModel.hasMorePages)
        XCTAssertFalse(viewModel.isLoadingFilter)
    }

    @MainActor
    func testPaginationAppendsWithoutDuplicates() async {
        let seed = MockData.journalEntries
        let viewModel = makeViewModel(entries: seed, pageSize: 5)
        await viewModel.start()

        XCTAssertEqual(viewModel.entries.count, 5)
        XCTAssertTrue(viewModel.hasMorePages)

        await viewModel.loadNextPage()
        XCTAssertEqual(viewModel.entries.count, 10)
        XCTAssertTrue(viewModel.hasMorePages)

        await viewModel.loadNextPage()
        XCTAssertEqual(viewModel.entries.count, seed.count)
        XCTAssertFalse(viewModel.hasMorePages, "A short page ends pagination")

        // No duplicates, newest first.
        let ids = viewModel.entries.map(\.id)
        XCTAssertEqual(Set(ids), Set(seed.map(\.id)))
        XCTAssertEqual(ids.count, Set(ids).count, "Pages must not introduce duplicate entries")
        let sorted = viewModel.entries.map(\.createdAt)
        XCTAssertEqual(sorted, sorted.sorted(by: >), "Entries stay newest-first across pages")

        // Exhausted: further loads are no-ops.
        await viewModel.loadNextPage()
        XCTAssertEqual(viewModel.entries.count, seed.count)
    }

    @MainActor
    func testFirstPageFailureSetsLoadFailedAndRetryRecovers() async {
        let repository = FailingJournalRepository()
        let viewModel = JournalListViewModel(journals: repository, pageSize: 5)

        await viewModel.start()
        XCTAssertTrue(viewModel.loadFailed, "A failed first page surfaces as an error state")
        XCTAssertFalse(viewModel.isLoadingFirstPage)
        XCTAssertTrue(viewModel.entries.isEmpty)

        repository.pagesShouldFail = false
        await viewModel.retryFirstPage()

        XCTAssertFalse(viewModel.loadFailed)
        XCTAssertEqual(viewModel.entries.count, 5)
    }

    @MainActor
    func testFilteredPaginationChainsPagesUntilDisplayedRowsGrow() async {
        // 12 entries, page size 2: with the .voice filter active, pages full
        // of other types must auto-chain instead of stalling.
        let viewModel = makeViewModel(pageSize: 2)
        await viewModel.start()

        viewModel.filter = .type(.voice)
        var safety = 0
        while viewModel.hasMorePages && safety < 20 {
            safety += 1
            guard let last = viewModel.displayedEntries.last else {
                // No voice entry displayed yet — chain from the seam directly.
                await viewModel.loadNextPage()
                continue
            }
            let before = viewModel.displayedEntries.count
            await viewModel.loadNextPageIfNeeded(after: last)
            if viewModel.displayedEntries.count == before && !viewModel.hasMorePages {
                break
            }
        }

        let expectedVoiceCount = MockData.journalEntries.filter { $0.type == .voice }.count
        XCTAssertEqual(viewModel.displayedEntries.count, expectedVoiceCount,
                       "All voice entries are reachable despite filter-empty pages")
    }

    @MainActor
    func testLiveStreamMergeDoesNotDuplicateFirstPage() async {
        // The live stream re-emits the newest window on start; merging it
        // with the already-loaded first page must not duplicate anything.
        let viewModel = makeViewModel(pageSize: 5)
        await viewModel.start()

        // Let the live stream's initial emission land.
        try? await Task.sleep(nanoseconds: 100_000_000)

        let ids = viewModel.entries.map(\.id)
        XCTAssertEqual(ids.count, Set(ids).count)
        XCTAssertEqual(viewModel.entries.count, 5)
    }
}
