import Foundation

/// Canned-but-plausible `AIService` for demo mode. Generations take ~1s so
/// loading states are visible; chat replies stream word-by-word.
@MainActor
final class MockAIService: AIService {

    private let generationDelay: UInt64
    private let wordDelay: UInt64

    init(
        generationDelay: UInt64 = 1_000_000_000,
        wordDelay: UInt64 = 45_000_000
    ) {
        self.generationDelay = generationDelay
        self.wordDelay = wordDelay
    }

    func generateSummary(journalId: String) async throws -> AIGeneration {
        try await Task.sleep(nanoseconds: generationDelay)
        return AIGeneration(text: MockData.cannedSummary, model: MockData.model)
    }

    func dailyPrompt() async throws -> [DailyPromptItem] {
        try await Task.sleep(nanoseconds: generationDelay)
        return MockData.cannedDailyPrompts
    }

    func generateMirrorEchoes(previousMirrors: [String]) async throws -> GeneratedMirrorEchoes {
        try await Task.sleep(nanoseconds: generationDelay)
        return MockData.cannedMirrorEchoes
    }

    func streamChatOpening(
        chatId: String, onPromptDetails: @escaping @MainActor @Sendable (PromptDetails) -> Void
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream {
            $0.yield("What is one moment from today you would like to remember?")
            $0.finish()
        }
    }

    func streamChatReply(chatId: String, message: String) -> AsyncThrowingStream<String, Error> {
        let reply = MockData.cannedChatReply
        let delay = wordDelay
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    // A brief "thinking" pause before the first token.
                    try await Task.sleep(nanoseconds: 600_000_000)
                    var isFirst = true
                    for word in reply.split(separator: " ") {
                        try Task.checkCancellation()
                        continuation.yield(isFirst ? String(word) : " " + word)
                        isFirst = false
                        try await Task.sleep(nanoseconds: delay)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    // Consumer walked away — end quietly.
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func requestIndex(journalId: String) async {
        // No-op in demo mode.
    }

    func transcribeJournal(journalId: String) async throws {
        // No-op in demo mode.
    }

    func transcribeClip(audio: Data, contentType: String) async throws -> String {
        try await Task.sleep(nanoseconds: generationDelay)
        return MockData.cannedClipTranscript
    }

    func relatedEntries(journalId: String, limit: Int) async throws -> [RelatedEntry] {
        [
            RelatedEntry(journalId: "mock-1", title: "A quiet morning", type: .text,
                         date: "2026-05-01", snippet: "You reflected on stillness.", score: 0.91),
            RelatedEntry(journalId: "mock-2", title: "First run back", type: .voice,
                         date: "2026-04-20", snippet: "You felt a return of energy.", score: 0.84),
        ]
    }

    func journalGraph() async throws -> JournalGraph {
        try await Task.sleep(nanoseconds: 200_000_000)
        return JournalGraph(
            nodes: [
                GraphNode(id: "mock-1", title: "A quiet morning", date: "2026-06-01", type: "text", degree: 2, timestamp: 1780272000),
                GraphNode(id: "mock-2", title: "On the trail again", date: "2026-06-03", type: "text", degree: 1, timestamp: 1780444800),
                GraphNode(id: "mock-3", title: "Hard conversation", date: "2026-06-05", type: "text", degree: 1, timestamp: 1780617600),
            ],
            links: [
                GraphLink(source: "mock-1", target: "mock-2", value: 0.88),
                GraphLink(source: "mock-1", target: "mock-3", value: 0.81),
            ]
        )
    }

    func deleteEntry(journalId: String) async throws {
        // No-op in demo mode.
    }

    /// What the next demo search returns. Nil means nothing matched.
    var searchOutcome: Result<JournalSearchOutcome, JournalSearchError>?

    func searchJournal(query: String) async throws -> JournalSearchOutcome {
        try await Task.sleep(nanoseconds: generationDelay)
        return try searchOutcome?.get() ?? JournalSearchOutcome(results: [])
    }

    func generateDailyReport(date: String?, force: Bool) async throws -> DailyInsightsReport {
        DailyInsightsReport(
            date: date ?? "2026-06-22",
            findings: "You frame slowing down as falling behind, yet your steadiest progress follows quiet days.",
            gem: "Rest, treated as part of the work, is where the steady progress hides.",
            emotionSummary: DevFlags.emotionDetection ? "Your day read as calm and quietly hopeful." : "",
            totalWords: 12_480, wordsToday: 812, streakCount: 7,
            emotions: DevFlags.emotionDetection ? [.init(name: "Calmness", score: 0.82), .init(name: "Contentment", score: 0.64), .init(name: "Hopefulness", score: 0.41)] : [],
            imageUrl: nil, sourceEntryIds: ["e1"]
        )
    }
}
