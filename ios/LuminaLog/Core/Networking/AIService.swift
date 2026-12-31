import Foundation

/// Errors surfaced by `AIService` implementations.
enum AIServiceError: Error {
    /// The requested AI operation isn't available on this path (e.g. `generateEntryAI`
    /// is only implemented on the zero-knowledge `ProxyAIService` path).
    case unavailable
    /// A server-side generation job reported failure. Carries the upstream message,
    /// which describes the provider failure and never the entry.
    case jobFailed(String)
    /// A generation job was still running when the client's poll ceiling was reached.
    /// The job keeps running server-side, so a later attempt usually collects it.
    case jobTimedOut
}

/// The per-entry AI artifacts produced together in one call: an optional
/// generated title plus summary, insights, and follow-up prompts. On the
/// zero-knowledge (Model-1) path the client generates them via `generateEntryAI`
/// and persists them itself (client-encrypted) so the server never sees the entry.
struct EntryAIBundle: Sendable {
    var title: String? = nil
    let summary: AIGeneration
    let insights: AIGeneration
    let prompts: AIPrompts
}

/// Hosted chat and voice context assembled on device for the current turn.
struct VoiceCallContext: Sendable {
    let name: String
    let bio: String
    let profile: [String: String]
    /// Everything the user wrote TODAY, fetched straight from the local DB (not RAG) so
    /// it is always present and current — the assistant's most-asked-about material.
    let todayContext: String
    let ragContext: String
    let focalEntry: String?
    /// Client memory context (for example, current user facts from "Memory").
    /// Defaulted so existing memberwise call sites keep compiling.
    var aboutMe: [String]? = nil
    var memoryContext: String? = nil
    /// Compact summary of recent open threads (spine/intent/feeling beats from the last 7 days).
    var recentThreads: String? = nil
    var personaId: String? = nil
    var companionSharing = false
    var webQuery: String? = nil
}

/// Today's three Mirror Echoes as returned by the server, one per time-of-day
/// slot. Plain text on the wire; the client seals each one before it ever
/// touches disk. A slot is nil when the model had nothing to ground it in
/// (e.g. no journal entries that week) and should simply be skipped.
struct GeneratedMirrorEchoes: Decodable, Equatable, Sendable {
    let morning: String?
    let afternoon: String?
    let evening: String?
    /// The entries sent to the model, exactly as sent. Filled by the client, never decoded.
    var sources: [MirrorSource] = []
    /// The exact prompt, when the server returned it.
    var prompt: MirrorPrompt? = nil
    var carousel: MirrorCarousel? = nil

    private enum CodingKeys: String, CodingKey { case morning, afternoon, evening }

    func text(for timeOfDay: TimeOfDay) -> String? {
        switch timeOfDay {
        case .morning: return morning
        case .afternoon: return afternoon
        case .evening: return evening
        }
    }
}

/// All AI features — backed by the proxy API in production
/// (routes per spec §4.1), canned responses in demo mode.
@MainActor
protocol AIService: AnyObject {

    /// Generate (and server-side persist) a summary for an entry.
    ///
    /// Insights and follow-up prompts are NOT generated on demand: the server
    /// produces them together with the summary in one call at index time and
    /// stores them on the entry (see `ensureEntryAIIndexed`). The Insights and
    /// Prompts tabs are read-only displays of those stored fields.
    func generateSummary(journalId: String) async throws -> AIGeneration

    /// Zero-knowledge (Model-1) only: generate the entry's summary + insights +
    /// prompts in ONE call from PLAINTEXT content, so the client can persist all
    /// three itself. On the non-ZK path the server produces these at index time and
    /// this is unused — the default implementation throws `.unavailable`.
    func generateEntryAI(journalId: String) async throws -> EntryAIBundle

    /// Zero-knowledge only: build the entry's cognitive map from PLAINTEXT content.
    /// The server is stateless, so the caller persists the result itself
    /// (client-encrypted) via `updateCognitiveMap`. Off the ZK path this is unused and
    /// the default implementation throws `.unavailable`.
    func generateEntryMap(journalId: String) async throws -> CognitiveMapGeneration

    /// Assemble the current user's hosted context for a text or spoken turn.
    func hostedConversationContext(for chat: Chat, message: String?, history: [ChatMessage], interview: Bool) async throws -> VoiceCallContext?

    /// Drops any per-call static context cached for faster voice turns.
    func clearVoiceCallContextCache()

    /// Today's five personalized prompts — one per life area — generated in a
    /// single server-side LLM call. The client caches them for the day.
    func dailyPrompt() async throws -> [DailyPromptItem]

    /// Generates today's three Mirror Echoes from the user's last seven days of
    /// entries. A slot comes back nil when there is nothing to ground it in.
    /// Zero-knowledge: the client decrypts and sends plaintext, the server
    /// persists nothing.
    func canGenerateMirror(owner: String?) -> Bool
    func generateMirrorEchoes(previousMirrors: [String]) async throws -> GeneratedMirrorEchoes

    func streamChatOpening(
        chatId: String, onPromptDetails: @escaping @MainActor @Sendable (PromptDetails) -> Void
    ) -> AsyncThrowingStream<String, Error>

    /// Streaming assistant reply — yields token/word deltas as they arrive.
    func streamChatReply(chatId: String, message: String) -> AsyncThrowingStream<String, Error>
    func streamChatReply(chatId: String, message: String, messageId: String?) -> AsyncThrowingStream<String, Error>
    func streamChatReply(
        chatId: String, message: String, messageId: String?,
        onPromptDetails: @escaping @MainActor @Sendable (PromptDetails) -> Void
    ) -> AsyncThrowingStream<String, Error>

    /// True when `streamChatReply` ALSO persists both the user message and the
    /// assistant reply to the chat store server-side (the production proxy,
    /// spec §5.4). When true the view model must NOT persist either side
    /// itself — otherwise every message is written twice and the conversation
    /// shows each message and reply doubled. Demo mode never writes back, so it
    /// leaves this `false` (the extension default) and the view model persists.
    var persistsChatReplies: Bool { get }

    /// Fire-and-forget request to (re)index an entry into the RAG store.
    /// Failures are swallowed; a server-side reconcile retries later.
    func requestIndex(journalId: String) async

    /// Server-side transcription via Whisper (Together AI or Venice AI, whichever the
    /// server's active provider resolves to) for voice/video entries.
    /// Downloads audio from S3, transcribes, updates Firestore
    /// content+transcriptStatus to ready, then re-indexes to Chroma.
    /// Throws on network or server error; the entry stays with
    /// transcriptStatus = failed when the server itself catches the error.
    func transcribeJournal(journalId: String) async throws

    /// Transcribe a recorded audio clip without persisting anything.
    /// POSTs raw audio bytes to `/v1/ai/transcribe-clip`; returns the transcript
    /// text. Used by the transcript editor to turn a voice memo into text.
    func transcribeClip(audio: Data, contentType: String) async throws -> String

    /// The 20 most semantically similar other entries (summary-embedding search).
    func relatedEntries(journalId: String, limit: Int) async throws -> [RelatedEntry]

    /// The whole-corpus similarity graph (entries = nodes, summary-vector
    /// similarity = edges) for the global constellation map.
    func journalSimilarityLinks() async throws -> [GraphLink]
    func journalGraph() async throws -> JournalGraph

    /// Best-effort server-side purge of an entry's remote artifacts: S3 media
    /// objects, RAG chunk embeddings, and the summary embedding. Does NOT delete
    /// the Firestore record — the client owns that.
    func deleteEntry(journalId: String) async throws

    /// Search the journal. Ranks passages on the server, then resolves only the
    /// referenced entries on this device. Returns an empty outcome when nothing
    /// matches and throws `JournalSearchError` when search cannot run. Never
    /// reads the whole library and never substitutes other entries.
    func searchJournal(query: String) async throws -> JournalSearchOutcome

    /// The account whose data this service reads, when known. Search uses it to
    /// discard results that arrive after the account changed.
    var signedInAccountID: String? { get }

    /// Generates (or returns the cached) daily insights report for `date` ("yyyy-MM-dd", default today).
    func generateDailyReport(date: String?, force: Bool) async throws -> DailyInsightsReport

    /// Background-prime the on-device semantic index off the request path (load synced
    /// vectors + backfill un-indexed entries), so the first AI request is already
    /// primed. Best-effort; only the zero-knowledge `ProxyAIService` does real work.
    func warmSemanticIndex() async
}

extension AIService {
    func journalSimilarityLinks() async throws -> [GraphLink] { try await journalGraph().links }
    func streamChatOpening(
        chatId: String, onPromptDetails: @escaping @MainActor @Sendable (PromptDetails) -> Void
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish(throwing: AIServiceError.unavailable) }
    }

    func streamChatReply(
        chatId: String, message: String, messageId: String?,
        onPromptDetails: @escaping @MainActor @Sendable (PromptDetails) -> Void
    ) -> AsyncThrowingStream<String, Error> {
        streamChatReply(chatId: chatId, message: message, messageId: messageId)
    }

    func streamChatReply(chatId: String, message: String, messageId: String?) -> AsyncThrowingStream<String, Error> {
        streamChatReply(chatId: chatId, message: message)
    }

    /// Default: the service does not persist chat messages, so the caller
    /// owns persistence. Only the production proxy overrides this to `true`.
    var persistsChatReplies: Bool { false }

    /// Default: only the zero-knowledge `ProxyAIService` path generates entry AI
    /// client-side. Every other conformer (mocks, test stubs) inherits this throw.
    func generateEntryAI(journalId: String) async throws -> EntryAIBundle {
        throw AIServiceError.unavailable
    }

    /// Default: only the zero-knowledge `ProxyAIService` builds cognitive maps. Every
    /// other conformer (mocks, test stubs) inherits this throw.
    func generateEntryMap(journalId: String) async throws -> CognitiveMapGeneration {
        throw AIServiceError.unavailable
    }

    func hostedConversationContext(for chat: Chat, message: String?, history: [ChatMessage], interview: Bool) async throws -> VoiceCallContext? { nil }
    func clearVoiceCallContextCache() {}

    /// Default: search is served only by the production proxy.
    func searchJournal(query: String) async throws -> JournalSearchOutcome {
        throw JournalSearchError.unavailable
    }

    var signedInAccountID: String? { nil }

    /// Default: no on-device index to warm (non-ZK paths and mocks). Only the
    /// zero-knowledge `ProxyAIService` overrides this.
    func warmSemanticIndex() async {}
    func canGenerateMirror(owner: String?) -> Bool { true }

    /// Default: only the zero-knowledge `ProxyAIService` gathers the week's
    /// entries and calls the server. Mocks and test stubs inherit the all-nil
    /// batch, which the coordinator treats as "nothing to schedule".
    func generateMirrorEchoes(previousMirrors: [String]) async throws -> GeneratedMirrorEchoes {
        GeneratedMirrorEchoes(morning: nil, afternoon: nil, evening: nil)
    }
}
