import XCTest
@testable import LuminaLog

final class JournalDetailViewModelTests: XCTestCase {

    @MainActor
    private final class RejectingDeleteRepository: JournalRepository {
        let base: MockJournalRepository
        init(entry: JournalEntry) { base = MockJournalRepository(entries: [entry]) }
        func recentEntries(limit: Int) -> AsyncStream<[JournalEntry]> { base.recentEntries(limit: limit) }
        func entriesToday(timezone: TimeZone) -> AsyncStream<[JournalEntry]> { base.entriesToday(timezone: timezone) }
        func entries(after: Date?, limit: Int) async throws -> [JournalEntry] { try await base.entries(after: after, limit: limit) }
        func fetchAllEntries() async throws -> [JournalEntry] { try await base.fetchAllEntries() }
        func entry(id: String) -> AsyncStream<JournalEntry?> { base.entry(id: id) }
        func save(_ entry: JournalEntry) async throws { try await base.save(entry) }
        func updateAIFields(id: String, title: String?, summary: AIGeneration?, insights: AIGeneration?, prompts: AIPrompts?) async throws {
            try await base.updateAIFields(id: id, title: title, summary: summary, insights: insights, prompts: prompts)
        }
        func updateCognitiveMap(id: String, map: CognitiveMapGeneration) async throws { try await base.updateCognitiveMap(id: id, map: map) }
        func updateContent(id: String, content: String, wordCount: Int, contentEditedAt: Date, appendedMedia: [MediaItem]) async throws {
            try await base.updateContent(id: id, content: content, wordCount: wordCount, contentEditedAt: contentEditedAt, appendedMedia: appendedMedia)
        }
        func applyEntryEdit(id: String, title: String, content: String, wordCount: Int, contentEditedAt: Date?, edit: EditRecord) async throws {
            try await base.applyEntryEdit(id: id, title: title, content: content, wordCount: wordCount, contentEditedAt: contentEditedAt, edit: edit)
        }
        func delete(id: String) async throws { throw JournalRepositoryError.entryNotFound(id: id) }
        func setExcludeFromShare(entryId: String, value: Bool) async throws { try await base.setExcludeFromShare(entryId: entryId, value: value) }
        func countEntries(on date: Date, excluding draftId: String) async throws -> Int { try await base.countEntries(on: date, excluding: draftId) }
    }

    // MARK: - Spy AI service

    /// Counts calls and supports a controllable delay + failure injection so
    /// in-flight guards and failure states are testable.
    @MainActor
    private final class SpyAIService: AIService {

        struct SpyError: Error {}

        var summaryCalls = 0
        var transcribeCalls = 0

        var delayNanos: UInt64 = 0
        var shouldFail = false
        /// A specific error to throw from the summary/entry-AI path (e.g. a
        /// cancellation) — takes precedence over `shouldFail`'s generic error.
        var errorToThrow: Error?
        var shouldFailTranscribe = false

        func generateSummary(journalId: String) async throws -> AIGeneration {
            summaryCalls += 1
            try await waitAndMaybeFail()
            return AIGeneration(text: "spy summary", model: "spy")
        }

        var entryAICalls = 0
        func generateEntryAI(journalId: String) async throws -> EntryAIBundle {
            entryAICalls += 1
            try await waitAndMaybeFail()
            return EntryAIBundle(
                summary: AIGeneration(text: "spy summary", model: "spy"),
                insights: AIGeneration(text: "spy insights", model: "spy"),
                prompts: AIPrompts(items: ["What next?"], model: "spy")
            )
        }

        func dailyPrompt() async throws -> [DailyPromptItem] { [DailyPromptItem(area: "Inner World", text: "spy daily prompt")] }

        func streamChatReply(chatId: String, message: String) -> AsyncThrowingStream<String, Error> {
            AsyncThrowingStream { $0.finish() }
        }

        func requestIndex(journalId: String) async {}

        var deleteCalls = 0
        var shouldFailDelete = false
        func deleteEntry(journalId: String) async throws {
            deleteCalls += 1
            if shouldFailDelete { throw SpyError() }
        }

        var transcribeClipCalls = 0
        var shouldFailTranscribeClip = false
        var clipTranscript = "spy clip transcript"
        func transcribeClip(audio: Data, contentType: String) async throws -> String {
            transcribeClipCalls += 1
            // Suspend like a real network call so the loading guard can observe
            // an in-flight retry (otherwise concurrent retries can't be tested).
            if delayNanos > 0 {
                try await Task.sleep(nanoseconds: delayNanos)
            }
            if shouldFailTranscribeClip {
                throw SpyError()
            }
            return clipTranscript
        }

        func relatedEntries(journalId: String, limit: Int) async throws -> [RelatedEntry] { [] }
        func journalGraph() async throws -> JournalGraph { JournalGraph(nodes: [], links: []) }

        func transcribeJournal(journalId: String) async throws {
            transcribeCalls += 1
            // Suspend like a real network call so the loading guard can observe
            // an in-flight retry (otherwise concurrent retries can't be tested).
            if delayNanos > 0 {
                try await Task.sleep(nanoseconds: delayNanos)
            }
            if shouldFailTranscribe {
                throw SpyError()
            }
        }

        func generateDailyReport(date: String?, force: Bool) async throws -> DailyInsightsReport {
            throw URLError(.cancelled)
        }

        private func waitAndMaybeFail() async throws {
            if delayNanos > 0 {
                try await Task.sleep(nanoseconds: delayNanos)
            }
            if let errorToThrow {
                throw errorToThrow
            }
            if shouldFail {
                throw SpyError()
            }
        }
    }

    /// Records that generation ran inside a background-activity grant.
    @MainActor
    private final class SpyBackgroundActivity: BackgroundActivityGranting {
        var runCount = 0
        func run<T>(_ name: String, _ body: () async throws -> T) async rethrows -> T {
            runCount += 1
            return try await body()
        }
    }

    // MARK: - Helpers

    @MainActor
    private func makeEntry(
        id: String = "entry-1",
        summary: AIGeneration? = nil,
        insights: AIGeneration? = nil,
        prompts: AIPrompts? = nil,
        contentEditedAt: Date? = nil
    ) -> JournalEntry {
        JournalEntry(
            id: id,
            userId: MockData.userId,
            type: .text,
            title: "Test entry",
            content: "Some journal content worth summarizing.",
            contentEditedAt: contentEditedAt,
            summary: summary,
            insights: insights,
            prompts: prompts
        )
    }

    @MainActor
    private func storedEntry(id: String, in repo: MockJournalRepository) async throws -> JournalEntry? {
        try await repo.entries(after: nil, limit: 100).first { $0.id == id }
    }

    // MARK: - Summary auto-generation

    @MainActor
    func testOpeningDuringFinalizationAndRecoverySharesOneSummary() async throws {
        let saved = DevFlags.aiModel1
        DevFlags.aiModel1 = true
        defer { DevFlags.aiModel1 = saved }
        let entry = makeEntry()
        let repo = MockJournalRepository(entries: [entry])
        let ai = SpyAIService()
        ai.delayNanos = 100_000_000
        let generator = EntryAIGenerator(journals: repo, ai: ai)
        let vm = JournalDetailViewModel(entryId: entry.id, journals: repo, ai: ai)
        let recovery = TranscriptBackfiller(journals: repo, ai: ai, recover: { _ in nil })
        let saving = Task { await generator.ensureAI(for: entry.id) }
        for _ in 0..<100 where ai.entryAICalls == 0 {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        async let opening: Void = vm.start()
        await recovery.regenerateDerivedAI(for: entry)
        await opening
        _ = await saving.value
        XCTAssertEqual(ai.entryAICalls, 1)
        let stored = try await storedEntry(id: entry.id, in: repo)
        XCTAssertEqual(stored?.summary?.text, "spy summary")
        XCTAssertEqual(vm.entry?.summary?.text, "spy summary")
        await vm.generateSummary()
        XCTAssertEqual(ai.entryAICalls, 2, "Explicit regeneration remains available")
    }


    @MainActor
    func testSummaryAutoGeneratesWhenNilAndPersists() async throws {
        let previousMode = DevFlags.aiModel1
        DevFlags.aiModel1 = false // This fixture asserts the legacy summary-only counter.
        defer { DevFlags.aiModel1 = previousMode }
        let repo = MockJournalRepository(entries: [makeEntry()])
        let ai = SpyAIService()

        let viewModel = JournalDetailViewModel(entryId: "entry-1", journals: repo, ai: ai)
        await viewModel.start()

        XCTAssertEqual(ai.summaryCalls, 1, "A nil summary triggers exactly one lazy generation")
        XCTAssertEqual(viewModel.entry?.summary?.text, "spy summary")
        XCTAssertEqual(viewModel.summaryState, .idle)

        // Persisted to the repository, not just held in memory.
        let saved = try await storedEntry(id: "entry-1", in: repo)
        XCTAssertEqual(saved?.summary?.text, "spy summary")

        // A second view model for the same entry must NOT regenerate.
        let second = JournalDetailViewModel(entryId: "entry-1", journals: repo, ai: ai)
        await second.start()
        XCTAssertEqual(ai.summaryCalls, 1, "Persisted summary suppresses re-generation on revisit")
        XCTAssertEqual(second.entry?.summary?.text, "spy summary")
    }

    // MARK: - Generation resilience (timeout + background activity)

    /// A stalled GENERATION (dead network) must resolve to `.failed` (the retry
    /// row) instead of spinning "Summarizing this entry…" forever.
    @MainActor
    func testGenerationTimeoutResolvesToFailed() async {
        // Exercise the production zero-knowledge path (generateEntryAI).
        let savedFlag = DevFlags.aiModel1
        DevFlags.aiModel1 = true
        defer { DevFlags.aiModel1 = savedFlag }

        let repo = MockJournalRepository(entries: [makeEntry()])
        let ai = SpyAIService()
        ai.delayNanos = 400_000_000              // 0.4s — longer than the test timeout
        let vm = JournalDetailViewModel(entryId: "entry-1", journals: repo, ai: ai)
        vm.generationTimeout = .milliseconds(50) // fire fast

        await vm.start()
        try? await Task.sleep(nanoseconds: 800_000_000)  // let any abandoned work settle

        XCTAssertEqual(vm.summaryState, .failed, "A stalled generation must time out, not spin forever")
        XCTAssertLessThanOrEqual(ai.entryAICalls, 1, "A timed-out generation must not storm-retry")
        XCTAssertNil(vm.entry?.summary, "A timed-out generation leaves the entry unchanged")
    }

    /// A hung PERSIST (a Firestore write whose server-ack never lands) is also
    /// bounded by the timeout, so the spinner can't be stranded after the LLM call.
    @MainActor
    func testPersistHangIsBoundedByTimeout() async {
        let repo = MockJournalRepository(entries: [makeEntry()])
        repo.updateAIFieldsDelayNanos = 2_000_000_000   // persist never returns in time
        let ai = SpyAIService()
        let vm = JournalDetailViewModel(entryId: "entry-1", journals: repo, ai: ai)
        vm.generationTimeout = .milliseconds(50)

        await vm.start()

        XCTAssertEqual(vm.summaryState, .failed, "A hung persist must not strand the spinner")
    }

    /// Generation runs inside a background-activity grant so a brief app
    /// backgrounding can't suspend (and abort) the in-flight request.
    @MainActor
    func testGenerationRunsUnderBackgroundActivity() async {
        let repo = MockJournalRepository(entries: [makeEntry()])
        let ai = SpyAIService()
        let bg = SpyBackgroundActivity()
        let vm = JournalDetailViewModel(entryId: "entry-1", journals: repo, ai: ai, backgroundActivity: bg)

        await vm.start()

        XCTAssertEqual(bg.runCount, 1, "Generation runs inside a background-activity grant")
        XCTAssertEqual(vm.summaryState, .idle)
        XCTAssertEqual(vm.entry?.summary?.text, "spy summary")
    }

    @MainActor
    func testSummaryDoesNotAutoGenerateWhenPresent() async {
        let entry = makeEntry(summary: AIGeneration(text: "existing", model: "m"))
        let repo = MockJournalRepository(entries: [entry])
        let ai = SpyAIService()

        let viewModel = JournalDetailViewModel(entryId: "entry-1", journals: repo, ai: ai)
        await viewModel.start()

        XCTAssertEqual(ai.summaryCalls, 0)
        XCTAssertEqual(viewModel.entry?.summary?.text, "existing")
    }

    @MainActor
    func testEmptyPromptsDoNotReplaceSavedSummary() async throws {
        let saved = DevFlags.aiModel1
        DevFlags.aiModel1 = true
        defer { DevFlags.aiModel1 = saved }

        let entry = makeEntry(
            summary: AIGeneration(text: "existing", model: "m"),
            insights: AIGeneration(text: "existing insights", model: "m"),
            prompts: AIPrompts(items: [], model: "m")
        )
        let repo = MockJournalRepository(entries: [entry])
        let ai = SpyAIService()

        let viewModel = JournalDetailViewModel(entryId: "entry-1", journals: repo, ai: ai)
        await viewModel.start()

        XCTAssertEqual(ai.entryAICalls, 0)
        XCTAssertEqual(viewModel.entry?.summary?.text, "existing")
        await viewModel.generateSummary()
        XCTAssertEqual(ai.entryAICalls, 1)
        XCTAssertEqual(ai.summaryCalls, 0, "The ZK path uses generateEntryAI, not generateSummary")
        XCTAssertEqual(viewModel.entry?.prompts?.items, ["What next?"])

        let stored = try await storedEntry(id: "entry-1", in: repo)
        XCTAssertEqual(stored?.prompts?.items, ["What next?"], "Backfilled prompts persist")
    }

    @MainActor
    func testFullyPopulatedEntryDoesNotRegenerateOnZeroKnowledgePath() async {
        let saved = DevFlags.aiModel1
        DevFlags.aiModel1 = true
        defer { DevFlags.aiModel1 = saved }

        let entry = makeEntry(
            summary: AIGeneration(text: "s", model: "m"),
            insights: AIGeneration(text: "i", model: "m"),
            prompts: AIPrompts(items: ["Q?"], model: "m")
        )
        let repo = MockJournalRepository(entries: [entry])
        let ai = SpyAIService()

        let viewModel = JournalDetailViewModel(entryId: "entry-1", journals: repo, ai: ai)
        await viewModel.start()

        XCTAssertEqual(ai.entryAICalls, 0, "A fully-populated entry never regenerates")
        XCTAssertEqual(ai.summaryCalls, 0)
    }

    @MainActor
    func testSummaryAutoGenerationFailureSetsFailedStateWithoutBlockingEntry() async {
        let repo = MockJournalRepository(entries: [makeEntry()])
        let ai = SpyAIService()
        ai.shouldFail = true

        let viewModel = JournalDetailViewModel(entryId: "entry-1", journals: repo, ai: ai)
        await viewModel.start()

        XCTAssertEqual(viewModel.summaryState, .failed)
        XCTAssertNotNil(viewModel.entry, "Failure never blocks the entry content")
        XCTAssertNil(viewModel.entry?.summary)

        // Retry succeeds and clears the failed state.
        ai.shouldFail = false
        await viewModel.generateSummary()
        XCTAssertEqual(viewModel.summaryState, .idle)
        XCTAssertEqual(viewModel.entry?.summary?.text, "spy summary")
    }

    /// Regression for the "generate → clear → regenerate" waste: a voice entry
    /// opens before its transcript lands (empty content), the transcript then
    /// arrives via a background full-document save, and a *second* background
    /// save (status settle) races in afterwards. The summary must generate
    /// EXACTLY ONCE and survive the racing save — no clobber, no second LLM call.
    @MainActor
    func testLateContentGeneratesOnceAndSurvivesRacingSave() async throws {
        let previousMode = DevFlags.aiModel1
        DevFlags.aiModel1 = false // This fixture asserts the legacy summary-only counter.
        defer { DevFlags.aiModel1 = previousMode }
        let pending = JournalEntry(
            id: "v1",
            userId: MockData.userId,
            type: .voice,
            title: "Voice note",
            content: "",                       // transcript not ready yet
            processingStatus: .transcribing
        )
        let repo = MockJournalRepository(entries: [pending])
        let ai = SpyAIService()

        let viewModel = JournalDetailViewModel(entryId: "v1", journals: repo, ai: ai)
        await viewModel.start()
        XCTAssertEqual(ai.summaryCalls, 0, "Nothing to summarize while content is empty")

        // Transcript arrives — background save with content but no AI fields.
        var transcribed = pending
        transcribed.content = "Some transcribed words worth summarizing."
        transcribed.processingStatus = .ready
        try await repo.save(transcribed)
        try await Task.sleep(nanoseconds: 200_000_000)   // listener lands + generates

        XCTAssertEqual(ai.summaryCalls, 1, "Content arrival triggers exactly one generation")
        XCTAssertEqual(viewModel.entry?.summary?.text, "spy summary")

        // A later racing pipeline save (still no AI fields) must neither wipe the
        // summary nor trigger a second generation.
        var settled = transcribed
        settled.processingStatus = nil
        try await repo.save(settled)
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(viewModel.entry?.summary?.text, "spy summary", "Racing save must not clobber the summary")
        XCTAssertEqual(ai.summaryCalls, 1, "No second, wasteful LLM call")
    }

    // MARK: - Cancellation resilience (paywall-gate remount)

    /// A cancellation — e.g. the paywall gate tearing down the app on a transient
    /// entitlement blip — is NOT a terminal failure: the state stays quiet/retryable
    /// instead of latching `.failed` (which surfaced as an empty/stuck card), and the
    /// auto-generation latch is released so a later attempt still runs.
    @MainActor
    func testCancellationIsNotTreatedAsFailure() async {
        let saved = DevFlags.aiModel1
        DevFlags.aiModel1 = false   // exercise the generateSummary path deterministically
        defer { DevFlags.aiModel1 = saved }

        let repo = MockJournalRepository(entries: [makeEntry()])
        let ai = SpyAIService()
        ai.errorToThrow = URLError(.cancelled)

        let viewModel = JournalDetailViewModel(entryId: "entry-1", journals: repo, ai: ai)
        await viewModel.start()

        XCTAssertEqual(viewModel.summaryState, .idle, "Cancellation must not surface as a failure")

        // The latch was released, so a subsequent successful generation still runs.
        ai.errorToThrow = nil
        await viewModel.generateSummary()
        XCTAssertEqual(viewModel.summaryState, .idle)
        XCTAssertEqual(viewModel.entry?.summary?.text, "spy summary")
    }

    /// Generation runs OFF the SwiftUI view task, so tearing down the enclosing task
    /// (as a paywall-gate remount does) does NOT cancel the in-flight LLM call — it
    /// completes and persists, so the entry's AI is never stranded empty.
    @MainActor
    func testGenerationSurvivesEnclosingTaskCancellation() async throws {
        let savedFlag = DevFlags.aiModel1
        DevFlags.aiModel1 = false   // assert against the generateSummary counter
        defer { DevFlags.aiModel1 = savedFlag }

        let repo = MockJournalRepository(entries: [makeEntry()])
        let ai = SpyAIService()
        ai.delayNanos = 200_000_000   // in flight long enough to cancel mid-call

        let viewModel = JournalDetailViewModel(entryId: "entry-1", journals: repo, ai: ai)

        // Mimic SwiftUI's `.task { start() }` being cancelled on view teardown.
        let task = Task { await viewModel.start() }
        try await Task.sleep(nanoseconds: 50_000_000)   // let generation begin
        task.cancel()
        await task.value

        // The detached generation finishes after the enclosing task was cancelled.
        try await Task.sleep(nanoseconds: 400_000_000)

        XCTAssertEqual(ai.summaryCalls, 1)
        XCTAssertEqual(viewModel.summaryState, .idle, "Generation completed, not cancelled")
        XCTAssertEqual(viewModel.entry?.summary?.text, "spy summary")
        let saved = try await storedEntry(id: "entry-1", in: repo)
        XCTAssertEqual(saved?.summary?.text, "spy summary", "It persists despite the teardown")
    }

    // MARK: - Regenerate visibility rule

    @MainActor
    func testSummaryStaleOnlyWhenEditedAfterGeneration() async {
        let generatedAt = Date(timeIntervalSinceNow: -3_600)
        let summary = AIGeneration(text: "s", generatedAt: generatedAt, model: "m")

        // Never edited → not stale.
        let untouched = MockJournalRepository(entries: [makeEntry(summary: summary)])
        let vm1 = JournalDetailViewModel(entryId: "entry-1", journals: untouched, ai: SpyAIService())
        await vm1.start()
        XCTAssertFalse(vm1.isSummaryStale)

        // Edited before the summary was generated → not stale.
        let editedBefore = MockJournalRepository(entries: [
            makeEntry(summary: summary, contentEditedAt: generatedAt.addingTimeInterval(-600))
        ])
        let vm2 = JournalDetailViewModel(entryId: "entry-1", journals: editedBefore, ai: SpyAIService())
        await vm2.start()
        XCTAssertFalse(vm2.isSummaryStale)

        // Edited after the summary was generated → stale, shows Regenerate.
        let editedAfter = MockJournalRepository(entries: [
            makeEntry(summary: summary, contentEditedAt: generatedAt.addingTimeInterval(600))
        ])
        let vm3 = JournalDetailViewModel(entryId: "entry-1", journals: editedAfter, ai: SpyAIService())
        await vm3.start()
        XCTAssertTrue(vm3.isSummaryStale)
    }

    // Insights and prompts are generated server-side (with the summary) at index
    // time and only displayed by the client, so there is no client-side
    // generation to unit-test here — see the server suite (summaryService /
    // summaryGenerator) for their generation + persistence coverage.

    // MARK: - In-flight guards

    @MainActor
    func testDoubleTapRegeneratesSummaryOnce() async {
        let previousMode = DevFlags.aiModel1
        DevFlags.aiModel1 = false // This fixture asserts the legacy summary-only counter.
        defer { DevFlags.aiModel1 = previousMode }
        let entry = makeEntry(summary: AIGeneration(text: "old", model: "m"))
        let repo = MockJournalRepository(entries: [entry])
        let ai = SpyAIService()
        ai.delayNanos = 100_000_000

        let viewModel = JournalDetailViewModel(entryId: "entry-1", journals: repo, ai: ai)
        await viewModel.start()
        XCTAssertEqual(ai.summaryCalls, 0)

        async let first: Void = viewModel.generateSummary()
        async let second: Void = viewModel.generateSummary()
        _ = await (first, second)

        XCTAssertEqual(ai.summaryCalls, 1)
        XCTAssertEqual(viewModel.entry?.summary?.text, "spy summary")
    }

    // MARK: - Deletion safety

    @MainActor
    func testDeleteMidGenerationDoesNotResurrectEntry() async throws {
        let entry = makeEntry(summary: AIGeneration(text: "s", model: "m"))
        let repo = MockJournalRepository(entries: [entry])
        let ai = SpyAIService()
        ai.delayNanos = 100_000_000

        let viewModel = JournalDetailViewModel(entryId: "entry-1", journals: repo, ai: ai)
        await viewModel.start()

        // Delete the entry while a summary (re)generation is still in flight.
        async let generation: Void = viewModel.generateSummary()
        try await Task.sleep(nanoseconds: 30_000_000)
        try await repo.delete(id: "entry-1")
        await generation

        let stored = try await storedEntry(id: "entry-1", in: repo)
        XCTAssertNil(stored, "Persisting an AI field must never recreate a deleted entry")
        XCTAssertEqual(viewModel.summaryState, .idle, "Not-found persistence is a silent no-op")
    }

    @MainActor
    func testMissingEntryDoesNotAutoGenerateSummary() async {
        let repo = MockJournalRepository(entries: [])
        let ai = SpyAIService()

        let viewModel = JournalDetailViewModel(entryId: "missing", journals: repo, ai: ai)
        await viewModel.start()

        XCTAssertTrue(viewModel.hasLoaded)
        XCTAssertNil(viewModel.entry)
        XCTAssertEqual(ai.summaryCalls, 0, "A nil stream emission must not trigger summary generation")
        XCTAssertEqual(viewModel.summaryState, .idle)
    }

    // MARK: - Live updates

    @MainActor
    func testEntryStreamUpdatesLive() async throws {
        let repo = MockJournalRepository(entries: [makeEntry(summary: AIGeneration(text: "s", model: "m"))])
        let viewModel = JournalDetailViewModel(entryId: "entry-1", journals: repo, ai: SpyAIService())
        await viewModel.start()

        var updated = try XCTUnwrap(viewModel.entry)
        updated.title = "Renamed elsewhere"
        try await repo.save(updated)

        // Let the live stream emission land.
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(viewModel.entry?.title, "Renamed elsewhere")
    }

    // MARK: - Transcript retry

    /// Minimal `MediaUploader` for the zero-knowledge retry path: resolves a real
    /// on-disk file for the entry's audio clip so `retryTranscription` can read
    /// the bytes and hand them to `transcribeClip`.
    @MainActor
    private final class StubMedia: MediaUploader {
        struct Unused: Error {}
        func upload(fileURL: URL, kind: MediaKind, journalId: String) async throws -> MediaItem { throw Unused() }
        func prepareUpload(fileURL: URL, kind: MediaKind, journalId: String) async throws -> PreparedUpload { throw Unused() }
        func presignUpload(s3Key: String?, kind: MediaKind, ext: String, bytes: Int, journalId: String) async throws -> (s3Key: String, url: URL) { throw Unused() }
        func viewURL(for s3Key: String) async throws -> URL { throw Unused() }
        func localFileURL(for s3Key: String) async throws -> URL {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(UUID().uuidString).m4a")
            try Data([0x1, 0x2, 0x3, 0x4]).write(to: url)
            return url
        }
    }

    /// A voice entry whose transcription failed: audio media item present,
    /// `transcriptStatus: .failed`. One typed fallback word so a longer retry
    /// transcript produces a positive word delta.
    @MainActor
    private func makeFailedVoiceEntry(id: String = "entry-1") -> JournalEntry {
        JournalEntry(
            id: id,
            userId: MockData.userId,
            type: .voice,
            title: "Voice note",
            content: "Typed.",
            media: [MediaItem(s3Key: "audio-key.m4a", kind: .audio)],
            transcriptStatus: .failed,
            summary: AIGeneration(text: "s", model: "m"),
            wordCount: 1
        )
    }

    @MainActor
    func testRetryTranscriptionTranscribesClipAndCreditsWordDelta() async {
        let repo = MockJournalRepository(entries: [makeFailedVoiceEntry()])
        let ai = SpyAIService()
        ai.clipTranscript = "one two three four five"   // 5 words; entry had 1 → +4
        let profiles = MockProfileRepository()

        let viewModel = JournalDetailViewModel(
            entryId: "entry-1", journals: repo, ai: ai, media: StubMedia(), profiles: profiles)
        await viewModel.start()
        XCTAssertEqual(viewModel.entry?.transcriptStatus, .failed)

        await viewModel.retryTranscription()

        XCTAssertEqual(ai.transcribeClipCalls, 1, "Retry transcribes the clip on-device (zero-knowledge)")
        XCTAssertEqual(viewModel.transcriptRetryState, .idle)
        XCTAssertEqual(viewModel.entry?.content, "one two three four five")
        XCTAssertEqual(viewModel.entry?.transcriptStatus, .ready)
        XCTAssertEqual(viewModel.entry?.wordCount, 5)
        // The regression: a failed-then-retried transcription now credits the
        // recovered words to the lifetime odometer (+4). The daily-goal total
        // itself is reconciled from today's entries by DailyGoalReconciler.
        XCTAssertEqual(profiles.recordedDeltas, [4])
    }

    @MainActor
    func testRetryTranscriptionFailureSetsFailedState() async {
        let repo = MockJournalRepository(entries: [makeFailedVoiceEntry()])
        let ai = SpyAIService()
        ai.shouldFailTranscribeClip = true
        let profiles = MockProfileRepository()

        let viewModel = JournalDetailViewModel(
            entryId: "entry-1", journals: repo, ai: ai, media: StubMedia(), profiles: profiles)
        await viewModel.start()

        await viewModel.retryTranscription()

        XCTAssertEqual(ai.transcribeClipCalls, 1)
        XCTAssertEqual(viewModel.transcriptRetryState, .failed)
        XCTAssertEqual(viewModel.entry?.content, "Typed.", "Failure leaves the entry untouched")
        XCTAssertEqual(viewModel.entry?.transcriptStatus, .failed)
        XCTAssertTrue(profiles.recordedDeltas.isEmpty, "A failed retry credits nothing")
    }

    @MainActor
    func testRetryTranscriptionDoubleTapFiresOnce() async {
        let repo = MockJournalRepository(entries: [makeFailedVoiceEntry()])
        let ai = SpyAIService()
        ai.delayNanos = 100_000_000

        let viewModel = JournalDetailViewModel(
            entryId: "entry-1", journals: repo, ai: ai, media: StubMedia())
        await viewModel.start()

        async let first: Void = viewModel.retryTranscription()
        async let second: Void = viewModel.retryTranscription()
        _ = await (first, second)

        XCTAssertEqual(ai.transcribeClipCalls, 1, "Loading guard blocks duplicate retry calls")
    }

    // MARK: - Delete

    @MainActor
    func testRejectedDeletePreservesEntryDraftAndRemoteArtifacts() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let drafts = DraftStore(directory: dir)
        var draft = DraftEntry(draftId: "entry-1", text: "keeper", promptText: nil,
                               createdAtEpoch: 1, updatedAtEpoch: 1, attachments: [])
        draft.handedOff = true
        drafts.upsert(draft)
        let repo = RejectingDeleteRepository(entry: makeEntry())
        let ai = SpyAIService()
        let model = JournalDetailViewModel(entryId: "entry-1", journals: repo, ai: ai, drafts: drafts)
        await model.start()
        await model.delete()
        XCTAssertTrue(model.deleteFailed)
        XCTAssertFalse(model.didDelete)
        XCTAssertNotNil(drafts.load("entry-1"))
        let stored = try await storedEntry(id: "entry-1", in: repo.base)
        XCTAssertNotNil(stored)
        XCTAssertEqual(ai.deleteCalls, 0)
    }

    @MainActor
    func testDeleteCallsRemoteThenRemovesRecord() async throws {
        let repo = MockJournalRepository(entries: [makeEntry()])
        let ai = SpyAIService()
        let viewModel = JournalDetailViewModel(entryId: "entry-1", journals: repo, ai: ai)
        await viewModel.start()

        await viewModel.delete()

        XCTAssertEqual(ai.deleteCalls, 1)
        XCTAssertTrue(viewModel.didDelete)
        let remaining = try await storedEntry(id: "entry-1", in: repo)
        XCTAssertNil(remaining)
    }

    @MainActor
    func testDeleteRemovesRecordEvenWhenRemoteFails() async throws {
        let repo = MockJournalRepository(entries: [makeEntry()])
        let ai = SpyAIService()
        ai.shouldFailDelete = true
        let viewModel = JournalDetailViewModel(entryId: "entry-1", journals: repo, ai: ai)
        await viewModel.start()

        await viewModel.delete()

        XCTAssertTrue(viewModel.didDelete)
        let remaining = try await storedEntry(id: "entry-1", in: repo)
        XCTAssertNil(remaining)
    }

    /// A failed entry keeps its handed-off draft as the retry source; deleting the
    /// entry must also prune that draft (entryId == draftId) so it doesn't leak.
    @MainActor
    func testDeletePrunesRetainedHandedOffDraft() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let drafts = DraftStore(directory: dir)
        var draft = DraftEntry(draftId: "entry-1", text: "keeper", promptText: nil,
                               createdAtEpoch: 1, updatedAtEpoch: 1, attachments: [])
        draft.handedOff = true
        drafts.upsert(draft)
        XCTAssertNotNil(drafts.load("entry-1"))

        let repo = MockJournalRepository(entries: [makeEntry()])
        let viewModel = JournalDetailViewModel(entryId: "entry-1", journals: repo,
                                               ai: SpyAIService(), drafts: drafts)
        await viewModel.start()

        await viewModel.delete()

        XCTAssertTrue(viewModel.didDelete)
        XCTAssertNil(drafts.load("entry-1"), "deleting the entry must prune its retained draft")
    }
}
