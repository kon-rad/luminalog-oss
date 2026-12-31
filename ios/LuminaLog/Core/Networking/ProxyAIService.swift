import Foundation
import os

/// `AIService` backed by the proxy API (routes per spec §4.1).
@MainActor
final class ProxyAIService: AIService {

    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "ai")

    private let api: ProxyAPIClient

    /// Down-samples + chunks a recording before it is uploaded to
    /// `/transcribe-clip` so no single request exceeds the server's 25 MB body
    /// limit (a long voice/video entry used to 413 forever). Injectable for tests.
    private let audioPreparer: AudioTranscriptionPreparing

    /// Max seconds per transcription chunk. At 16 kHz mono 32 kbps this encodes to
    /// ~2.4 MB, well under the server's 25 MB `/transcribe-clip` cap, with margin
    /// for container overhead. Longer recordings are split across several requests.
    private static let maxTranscriptionChunkSeconds: Double = 600

    // ── Model 1 (zero-knowledge) collaborators ────────────────────────────────
    // Optional and injected only by `AppServices.live()`. They are used ONLY on
    // the Model-1 path (`DevFlags.aiModel1` ON) to gather PLAINTEXT context on
    // device (decrypted entries, bio/profile, chat history) before sending it to
    // the server. When any required collaborator is missing we fall back to the
    // legacy ID-based path, so behavior is unchanged. Nil in mock wiring.
    private let journals: JournalRepository?
    private let profiles: ProfileRepository?
    private let chats: ChatRepository?
    /// Client-side store for generated daily reports. Injected only by
    /// `AppServices.live()`. On the zero-knowledge path (`DevFlags.aiModel1` ON)
    /// the server returns the card but never persists it (no DEK), so
    /// `generateDailyReport` writes it here so the Home feed can read it back.
    /// Nil in mock wiring.
    private let dailyReports: DailyReportRepository?
    /// Server-backed semantic index (`ServerSemanticIndex`). Injected only by
    /// `AppServices.live()`; used on the Model-1 path (`DevFlags.aiModel1` ON) to
    /// rank RAG context via `/v1/rag/search`. Nil in mocks.
    private let coordinator: SemanticIndexCoordinating?
    typealias AccountGuard = @MainActor () throws -> Void
    /// Production supplies the same login-revision guard used by local inference.
    var conversationAccountGuard: (@MainActor (String) throws -> AccountGuard)?
    /// Verifies current AI data-sharing consent before outbound hosted requests
    /// include personal memory context. Nil in unit tests that omit consent.
    var aiConsentGuard: (@MainActor () -> Bool)?
    /// A nil query selects important opening memories. Follow-ups use the same
    /// query as journal retrieval to include active memories about this topic.

    var memorySearch: (@MainActor @Sendable (String, Date) async throws -> String?)?
    struct RegularMemory: Sendable {
        var aboutMe: [String]? = nil
        var related: String? = nil
    }
    var regularMemoryProvider: (@MainActor @Sendable (String?, Date) async -> RegularMemory)?
    var memoryContextProvider: (@MainActor @Sendable (String?, Date) async -> String?)?
    /// Builds the full About me portrait for the user's AI clone persona.
    var clonePortraitProvider: (@MainActor @Sendable (Date) async -> String?)?
    /// Per-call static context snapshot so live voice turns avoid re-decrypting
    /// profile, recent entries and 25 prior chats on every single turn.
    private struct VoiceCallStaticSnapshot: Sendable {
        let chatId: String
        let userId: String
        let profile: UserProfile?
        let entries: [JournalEntry]
        let recentText: String
        let todayContext: String
        let focalEntry: String?
        let priorSessions: PriorSessions
        let recentThreads: String?
        let baseMemory: RegularMemory
    }
    private var voiceStaticSnapshot: VoiceCallStaticSnapshot?

    func clearVoiceCallContextCache() {
        voiceStaticSnapshot = nil
    }
    /// Builds a Mirror chat's focal context from its message id
    /// (`MirrorChatContext.focalText`). Set by `AppServices`; nil in mocks.
    var mirrorFocalProvider: (@MainActor @Sendable (String) async -> String?)?
    /// Injected clock so Model-1 recency scoring / day bounds are testable.
    private let now: () -> Date

    /// Seconds between map-job polls, and the wall-clock ceiling on one wait.
    /// Injectable so tests walk the loop without sleeping for real.
    private let mapPollInterval: TimeInterval
    private let mapPollCeiling: TimeInterval

    /// On the LEGACY path the proxy's `/v1/ai/chat` route writes both the user
    /// message and the streamed reply to Firestore (spec §5.4), so the client must
    /// not also persist them. On the MODEL-1 path (`DevFlags.aiModel1` ON) the
    /// server does NOT persist (it has no DEK), so the client owns persistence and
    /// re-encryption via the existing chat repository, hence this flips to
    /// `false`, which makes `ChatViewModel` write both messages itself.
    /// See `AIService.persistsChatReplies`.
    var persistsChatReplies: Bool { !DevFlags.aiModel1 }

    init(
        api: ProxyAPIClient,
        journals: JournalRepository? = nil,
        profiles: ProfileRepository? = nil,
        chats: ChatRepository? = nil,
        dailyReports: DailyReportRepository? = nil,
        coordinator: SemanticIndexCoordinating? = nil,
        audioPreparer: AudioTranscriptionPreparing = AudioTranscriptionPreparer(),
        mapPollInterval: TimeInterval = 2,
        mapPollCeiling: TimeInterval = 180,
        now: @escaping () -> Date = Date.init
    ) {
        self.api = api
        self.audioPreparer = audioPreparer
        self.mapPollInterval = mapPollInterval
        self.mapPollCeiling = mapPollCeiling
        self.journals = journals
        self.profiles = profiles
        self.chats = chats
        self.dailyReports = dailyReports
        self.coordinator = coordinator
        self.now = now
    }

    // MARK: - DTOs

    private struct JournalIdBody: Encodable {
        let journalId: String
    }

    private struct EmptyBody: Encodable {}

    private struct GenerationResponse: Decodable {
        let text: String
        let model: String?
        let generatedAt: Date?
    }

    private struct EntryAIResponse: Decodable {
        let title: String?
        let summary: String
        let insights: String
        let prompts: [String]
        let model: String?
        let generatedAt: Date?
    }

    /// The finished map. Internal (not private) so the pure response-to-model
    /// mapping below can be unit-tested without a network.
    struct EntryMapResponse: Decodable {
        let v: Int?
        let beats: [Beat]
        let edges: [MapEdge]
        let model: String?
        let generatedAt: Date?
    }

    /// `POST /v1/ai/entry-map` now answers 202 with a ticket, not a map.
    struct EntryMapJobTicket: Decodable {
        let jobId: String
    }

    enum EntryMapJobStatus: String, Decodable {
        case pending, done, failed
    }

    /// `GET /v1/ai/entry-map/{jobId}`. One shape for all three states, so the map's
    /// fields are optional and only populated when `status` is `done`.
    struct EntryMapJobResponse: Decodable {
        let status: EntryMapJobStatus
        let error: String?
        let v: Int?
        let beats: [Beat]?
        let edges: [MapEdge]?
        let model: String?
        let generatedAt: Date?

        /// The map, when this response carries one.
        var completed: EntryMapResponse? {
            guard status == .done, let beats, let edges else { return nil }
            return EntryMapResponse(
                v: v, beats: beats, edges: edges, model: model, generatedAt: generatedAt
            )
        }
    }

    private struct DailyPromptResponse: Decodable {
        let story: DailyPromptItem?
        let stories: [DailyPromptItem]?
        /// The five area-anchored prompts (new server). Optional so an older
        /// server that returns only `text` still decodes.
        let prompts: [DailyPromptItem]?
        /// First prompt's text, always present; the single-prompt fallback.
        let text: String?
    }

    private struct DailyMirrorResponse: Decodable {
        let morning: String?
        let afternoon: String?
        let evening: String?
        let carousel: MirrorCarousel?
        let prompt: MirrorPrompt?
    }

    private struct ChatBody: Encodable {
        let chatId: String
        let message: String
    }

    private struct OpeningBody: Encodable {
        let chatId: String
        let opening = true
        let history: [Model1Requests.ChatBody.Turn] = []
    }

    /// One SSE chunk of a streamed chat reply.
    private struct ChatDelta: Decodable {
        let delta: String?
        let tool: String?
        let active: Bool?
    }

    private struct ChatPromptEvent: Decodable {
        let promptDetails: PromptDetails
    }

    private struct TranscriptResponse: Decodable {
        let text: String
    }

    private struct RelatedBody: Encodable {
        let journalId: String
        let limit: Int
    }

    private struct RelatedResponse: Decodable {
        let related: [RelatedEntry]
    }

    // MARK: - AIService

    func generateSummary(journalId: String) async throws -> AIGeneration {
        // ── Model 1 (zero-knowledge) branch, flag flips ON at the 1d cutover ──
        // Send the entry's PLAINTEXT content + type; the server uses it verbatim
        // and never decrypts. Falls back to the legacy ID body when the flag is
        // off or the entry can't be read locally.
        var body: any Encodable = JournalIdBody(journalId: journalId)
        if DevFlags.aiModel1, let journals,
           let entry = await firstEmission(journals.entry(id: journalId)).flatMap({ $0 }) {
            body = Model1Requests.SummaryBody(
                journalId: journalId,
                content: entry.content,
                type: entry.type.rawValue
            )
        }
        let response: GenerationResponse =
            try await api.post(path: "/v1/ai/summary", body: body)
        return AIGeneration(
            text: response.text,
            generatedAt: response.generatedAt ?? Date(),
            model: response.model ?? ""
        )
    }

    func generateEntryAI(journalId: String) async throws -> EntryAIBundle {
        // Zero-knowledge only: send the entry's PLAINTEXT content; the stateless
        // /entry-ai endpoint returns summary + insights + prompts in one call and the
        // caller persists all three client-encrypted. Reached only when the ZK flag is
        // on and the entry is readable locally (the Insights/Prompts tabs guard on it).
        guard DevFlags.aiModel1, let journals,
              let entry = await firstEmission(journals.entry(id: journalId)).flatMap({ $0 }) else {
            throw AIServiceError.unavailable
        }
        let response: EntryAIResponse = try await api.post(
            path: "/v1/ai/entry-ai",
            body: Model1Requests.EntryAIBody(content: entry.content, type: entry.type.rawValue)
        )
        let at = response.generatedAt ?? Date()
        let model = response.model ?? ""
        return EntryAIBundle(
            title: response.title,
            summary: AIGeneration(text: response.summary, generatedAt: at, model: model),
            insights: AIGeneration(text: response.insights, generatedAt: at, model: model),
            prompts: AIPrompts(items: response.prompts, generatedAt: at, model: model)
        )
    }

    func generateEntryMap(journalId: String) async throws -> CognitiveMapGeneration {
        // Zero-knowledge only: send the entry's PLAINTEXT content. The stateless
        // /entry-map endpoint returns beats + edges and retains nothing; the caller
        // encrypts and persists the map itself.
        guard DevFlags.aiModel1, let journals,
              let entry = await firstEmission(journals.entry(id: journalId)).flatMap({ $0 }) else {
            throw AIServiceError.unavailable
        }
        // The server generates asynchronously: the POST starts a job and answers with a
        // ticket, and the map arrives on a later poll. The pipeline takes 85 to 190
        // seconds, which is well past any request timeout, so waiting on the POST was
        // never going to work.
        let ticket: EntryMapJobTicket = try await api.post(
            path: "/v1/ai/entry-map",
            body: Model1Requests.EntryMapBody(content: entry.content, type: entry.type.rawValue)
        )
        return try await pollEntryMap(jobId: ticket.jobId)
    }

    /// Polls a map job to completion.
    ///
    /// Deliberately uses `Date()` and not the injected `now`: the injected clock is
    /// fixed in some tests, and a deadline measured against a frozen clock never
    /// expires. Cancellation propagates out of `Task.sleep` as `CancellationError`,
    /// which `EntryAIGenerator` already classifies as "torn down, not failed", so a
    /// view teardown mid-poll correctly does not spend an attempt.
    private func pollEntryMap(jobId: String) async throws -> CognitiveMapGeneration {
        let deadline = Date().addingTimeInterval(mapPollCeiling)
        while Date() < deadline {
            let response: EntryMapJobResponse = try await api.get(path: "/v1/ai/entry-map/\(jobId)")
            switch response.status {
            case .done:
                guard let completed = response.completed else { throw AIServiceError.unavailable }
                return Self.generation(from: completed)
            case .failed:
                throw AIServiceError.jobFailed(response.error ?? "Cognitive map generation failed")
            case .pending:
                try await Task.sleep(nanoseconds: UInt64(mapPollInterval * 1_000_000_000))
            }
        }
        // The job keeps running on the server, and jobs are deduped by content, so the
        // next attempt re-POSTs the same content and collects it on its first poll.
        throw AIServiceError.jobTimedOut
    }

    /// Pure mapping from the wire response to the stored model. Split out so it is
    /// unit-testable without a network, and `nonisolated` because it touches no actor
    /// state (the enclosing type is @MainActor).
    nonisolated static func generation(from response: EntryMapResponse) -> CognitiveMapGeneration {
        CognitiveMapGeneration(
            map: CognitiveMap(v: response.v ?? 1, beats: response.beats, edges: response.edges),
            generatedAt: response.generatedAt ?? Date(),
            model: response.model ?? "",
            version: CognitiveMapGeneration.currentVersion
        )
    }

    func dailyPrompt() async throws -> [DailyPromptItem] {
        // ── Model 1 (zero-knowledge) branch ──────────────────────────────────
        // Send the user's most-recent entries as PLAINTEXT plus the decrypted
        // name/profile. Falls back to the legacy empty body when off / unavailable.
        var body: any Encodable = EmptyBody()
        if DevFlags.aiModel1, let journals {
            let entries = await firstEmission(journals.recentEntries(limit: 5)) ?? []
            let profile = await loadProfile()
            body = Model1Requests.DailyPromptBody(
                name: profile?.displayName ?? "",
                profile: profile.map { Model1Requests.profileFields(from: $0.details) } ?? [:],
                entries: Model1Requests.promptEntries(from: entries),
                storySet: true
            )
        }
        let response: DailyPromptResponse =
            try await api.post(path: "/v1/ai/daily-prompt", body: body)
        if let stories = response.stories, !stories.isEmpty { return stories }
        if let prompts = response.prompts, !prompts.isEmpty {
            return (response.story.map { [$0] } ?? []) + prompts
        }
        // Older server: only a single `text`, wrap it so the carousel still renders.
        if let text = response.text, !text.isEmpty {
            return [DailyPromptItem(area: "Reflection", text: text)]
        }
        return []
    }

    var mirrorUnlocked: ((String) -> Bool)?

    func canGenerateMirror(owner: String?) -> Bool {
        guard let owner, !owner.isEmpty, owner == signedInAccountID else { return false }
        return aiConsentGuard?() == true && mirrorUnlocked?(owner) == true
    }

    func generateMirrorEchoes(previousMirrors: [String]) async throws -> GeneratedMirrorEchoes {
        let empty = GeneratedMirrorEchoes(morning: nil, afternoon: nil, evening: nil)
        let reference = now()
        guard let owner = signedInAccountID, canGenerateMirror(owner: owner), let journals, let chats,
              let since = Calendar.current.date(byAdding: .day, value: -7, to: reference) else { return empty }
        let entries = MirrorSelection.entries(try await journals.entriesSince(since), owner: owner, since: since, now: reference)
        let ids = Set(entries.map(\.id))
        var sources = Model1Requests.mirrorSources(from: entries, since: since, limit: entries.count)
        guard canGenerateMirror(owner: owner) else { throw CancellationError() }
        let threads = try await chats.fetchAllChatsWithSource().chats
        for thread in threads where MirrorSelection.eligible(thread, owner: owner, since: since, entryIDs: ids) {
            guard canGenerateMirror(owner: owner), !Task.isCancelled else { throw CancellationError() }
            let turns = try await chats.fetchMessages(chatId: thread.id)
            if let source = MirrorSelection.source(thread, messages: turns, since: since, now: reference) {
                sources.append(source)
            }
        }
        guard !sources.isEmpty else { return empty }
        // Divide the excerpt budget across all eligible records so a prolific
        // journal or persona cannot displace the other conversations.
        sources = MirrorSelection.budgeted(sources)
        let profile = await loadProfile()
        guard profile?.id == owner, canGenerateMirror(owner: owner), !Task.isCancelled else { throw CancellationError() }
        let dateFormatter = DateFormatter()
        dateFormatter.calendar = Calendar(identifier: .gregorian)
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.timeZone = TimeZone(identifier: profile?.timezone ?? "") ?? .current
        dateFormatter.dateFormat = "yyyy-MM-dd"
        let body = Model1Requests.DailyMirrorBody(
            entries: sources.map {
                .init(id: $0.id, type: $0.type, title: $0.title, content: $0.content,
                      createdAt: ISO8601DateFormatter().string(from: $0.createdAt))
            },
            previousMirrors: Array(previousMirrors.prefix(12)),
            localDate: dateFormatter.string(from: now())
        )
        let response: DailyMirrorResponse =
            try await api.post(path: "/v1/ai/daily-mirror", body: body)
        guard canGenerateMirror(owner: owner) else { throw CancellationError() }
        return GeneratedMirrorEchoes(
            morning: response.morning, afternoon: response.afternoon, evening: response.evening,
            sources: sources, prompt: response.prompt, carousel: response.carousel
        )
    }

    func streamChatReply(chatId: String, message: String) -> AsyncThrowingStream<String, Error> {
        streamChatReply(chatId: chatId, message: message, messageId: nil)
    }

    func streamChatReply(chatId: String, message: String, messageId: String?) -> AsyncThrowingStream<String, Error> {
        streamChatReply(chatId: chatId, message: message, messageId: messageId, onPromptDetails: { _ in })
    }

    func streamChatReply(
        chatId: String, message: String, messageId: String?,
        onPromptDetails: @escaping @MainActor @Sendable (PromptDetails) -> Void
    ) -> AsyncThrowingStream<String, Error> {
        streamChatTurn(chatId: chatId, message: message, messageId: messageId, onPromptDetails: onPromptDetails)
    }

    func streamChatOpening(
        chatId: String, onPromptDetails: @escaping @MainActor @Sendable (PromptDetails) -> Void
    ) -> AsyncThrowingStream<String, Error> {
        streamChatTurn(chatId: chatId, message: nil, messageId: nil, onPromptDetails: onPromptDetails)
    }

    func temporaryTurn(chat: Chat, history: [ChatMessage], message: ChatMessage?) -> AsyncThrowingStream<String, Error> {
        streamChatTurn(chatId: chat.id, message: message?.text, messageId: message?.id,
                       temporary: (chat, history), onPromptDetails: { _ in })
    }

    func streamChatTurn(
        chatId: String, message: String?, messageId: String?,
        temporary: (Chat, [ChatMessage])? = nil,
        onSearch: @escaping @MainActor @Sendable (Bool) -> Void = { _ in },
        onPromptDetails: @escaping @MainActor @Sendable (PromptDetails) -> Void
    ) -> AsyncThrowingStream<String, Error> {
        let startingAccount = api.modelSettings?.accountID
        let startGuard = Result { try startingAccount.flatMap { try conversationAccountGuard?($0) } }
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let validateSession = try startGuard.get()
                    guard startingAccount == self.api.modelSettings?.accountID else { throw AIModelSettingsError.accountChanged }
                    try validateSession?()
                    // ── Model 1 (zero-knowledge) branch ─────────────────────────
                    // Build every piece of context as PLAINTEXT on device (bio,
                    // profile, decrypted chat history, client-side RAG
                    // `journalContext`, focal entry) and POST it. The server never
                    // decrypts and, critically, does NOT persist the messages on
                    // this path; `ChatViewModel` persists + re-encrypts both sides
                    // client-side because `persistsChatReplies` is false when the
                    // flag is on. Flag flips ON at the 1d cutover.
                    guard let chats else { throw AIServiceError.unavailable }
                    let chat: Chat
                    if let (session, _) = temporary {
                        guard session.isTemporary, session.personaId != nil, session.id == chatId else {
                            throw AIServiceError.unavailable
                        }
                        chat = session
                    } else {
                        guard let saved = try await chats.fetchChat(id: chatId),
                              !saved.isTemporary else { throw AIServiceError.unavailable }
                        chat = saved
                    }
                    try validateSession?()
                    try self.checkAccount(for: chat)
                    let body: any Encodable
                    if chat.personaId != nil || (DevFlags.aiModel1 && journals != nil && profiles != nil) {
                        body = try await self.buildModel1ChatBody(
                            chat: chat, message: message, messageId: messageId, chats: chats, temporaryHistory: temporary?.1
                        )
                    } else if let message {
                        body = ChatBody(chatId: chatId, message: message)
                    } else {
                        body = OpeningBody(chatId: chatId)
                    }

                    try validateSession?()
                    try self.checkAccount(for: chat)
                    try self.checkConsent()
                    let events = self.api.streamEvents(path: "/v1/ai/chat", body: body, forAccount: chat.userId)
                    for try await payload in events {
                        try validateSession?()
                        try self.checkAccount(for: chat)
                        // Server sends JSON chunks `{"delta": "..."}`;
                        // fall back to raw text for plain SSE payloads.
                        if let data = payload.data(using: .utf8),
                           let chunk = try? JSONDecoder().decode(ChatDelta.self, from: data) {
                            if chunk.tool == "web", let active = chunk.active {
                                onSearch(active)
                            } else if let delta = chunk.delta, !delta.isEmpty {
                                continuation.yield(delta)
                            } else if let event = try? JSONDecoder().decode(ChatPromptEvent.self, from: data) {
                                onPromptDetails(event.promptDetails)
                            }
                        } else {
                            continuation.yield(payload)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func requestIndex(journalId: String) async {
        // Model 1 (zero-knowledge): entries are (re)indexed via
        // `IndexingJournalRepository` → `ServerSemanticIndex` on save/edit, so this
        // legacy id-based index call is redundant. Skip it.
        if DevFlags.aiModel1 { return }
        // Fire-and-forget: indexing failures are reconciled server-side.
        try? await AIRequestContext.$origin.withValue(.background) {
            try await api.post(path: "/v1/rag/index", body: JournalIdBody(journalId: journalId))
        }
    }

    func transcribeJournal(journalId: String) async throws {
        // Model 1 (zero-knowledge): the server can't decrypt the audio, so there is no
        // server-side re-transcription. Voice/video entries already carry their
        // on-device live-dictation transcript as their content, so this is a no-op
        // (avoids a 500). A future on-device Whisper/Speech re-pass can replace this.
        if DevFlags.aiModel1 { return }
        try await api.post(path: "/v1/ai/transcribe", body: JournalIdBody(journalId: journalId))
    }

    func transcribeClip(audio: Data, contentType: String) async throws -> String {
        // Down-sample to 16 kHz mono AAC and split into ≤10-min chunks so no upload
        // trips the server's 25 MB body limit; transcribe each chunk and join. A
        // long recording used to be POSTed whole and 413 forever (stalling the
        // entry). Preparation needs a file, so stage the bytes to a temp file first.
        let ext = AudioContentType.pathExtension(forMime: contentType)
        let sourceURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("clip-src-\(UUID().uuidString).\(ext)")
        try audio.write(to: sourceURL)
        defer { try? FileManager.default.removeItem(at: sourceURL) }

        let chunks: [URL]
        do {
            chunks = try await audioPreparer.prepareChunks(
                from: sourceURL, maxChunkSeconds: Self.maxTranscriptionChunkSeconds)
        } catch {
            // Preparation failed (unreadable/odd container). Fall back to a direct
            // upload of the original, the server accepts it when it's under the
            // limit, and rejects it with a terminal 413 (handled by the caller's
            // `.unsupported` marking) when it genuinely can't be sent.
            Self.logger.error("audio prepare failed, uploading original: \(error.localizedDescription, privacy: .public)")
            return try await transcribeChunk(audio, contentType: contentType)
        }
        defer { chunks.forEach { try? FileManager.default.removeItem(at: $0) } }

        var parts: [String] = []
        for url in chunks {
            let data = try Data(contentsOf: url)
            let text = try await transcribeChunk(data, contentType: "audio/m4a")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { parts.append(text) }
        }
        return parts.joined(separator: " ")
    }

    /// One raw `/transcribe-clip` request for a single prepared chunk.
    private func transcribeChunk(_ data: Data, contentType: String) async throws -> String {
        let response: TranscriptResponse = try await api.postRaw(
            path: "/v1/ai/transcribe-clip",
            body: data,
            contentType: contentType
        )
        return response.text
    }

    func relatedEntries(journalId: String, limit: Int) async throws -> [RelatedEntry] {
        // ── Model 1 (zero-knowledge) branch ──────────────────────────────────
        // Server semantic search on the focal entry's OWN text (`/v1/rag/search`
        // returns entry ids), drop the entry itself, and map the neighbours from the
        // local decrypted corpus.
        if DevFlags.aiModel1, let journals, let coordinator {
            let entries = try await journals.fetchAllEntries()
            guard let focal = entries.first(where: { $0.id == journalId }) else { return [] }
            let ids = try await coordinator.search(query: focal.title + "\n" + focal.content, k: limit + 1)
            let byId = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let neighbours = ids.filter { $0 != journalId }.prefix(limit)
            let n = max(neighbours.count, 1)
            return neighbours.enumerated().compactMap { index, id in
                guard let entry = byId[id] else { return nil }
                return RelatedEntry(
                    journalId: entry.id,
                    title: entry.title,
                    type: entry.type,
                    date: Self.dateFormatter.string(from: entry.updatedAt),
                    snippet: Self.snippet(from: entry.content, query: ""),
                    score: Double(n - index) / Double(n)
                )
            }
        }
        let response: RelatedResponse = try await api.post(
            path: "/v1/rag/related",
            body: RelatedBody(journalId: journalId, limit: limit)
        )
        return response.related
    }

    /// Server-computed similarity edges over `POST /v1/rag/graph`, re-attached to
    /// locally-decrypted titles/dates/types (the server holds no text). The server
    /// returns entry-id node + edge lists; edges outside the local corpus
    /// (e.g. just deleted) are dropped.
    private struct ServerGraphResponse: Decodable {
        let nodes: [String]
        let edges: [Edge]
        struct Edge: Decodable { let a: String; let b: String; let score: Double }
    }

    private func graphResponse() async throws -> ServerGraphResponse {
        try await api.post(path: "/v1/rag/graph", body: EmptyBody())
    }

    // Home already has the vault timeline. Avoid a second full journal read.
    func journalSimilarityLinks() async throws -> [GraphLink] {
        try await graphResponse().edges.map { GraphLink(source: $0.a, target: $0.b, value: $0.score) }
    }

    func journalGraph() async throws -> JournalGraph {
        guard let journals else { throw JournalSearchError.unavailable }
        let library = try await journals.fetchAllEntriesWithSource()
        let entries = library.entries.sorted {
            ($0.createdAt, $0.id) < ($1.createdAt, $1.id)
        }
        let resp: ServerGraphResponse? = try? await graphResponse()
        try Task.checkCancellation()
        let ids = Set(entries.map(\.id))
        var degree: [String: Int] = [:]
        var links: [GraphLink] = []
        var pairs = Set<Set<String>>()
        func connect(_ a: String, _ b: String, _ score: Double, _ reason: String?) {
            guard a != b, ids.contains(a), ids.contains(b), pairs.insert([a, b]).inserted else { return }
            links.append(GraphLink(source: a, target: b, value: score, subject: reason))
            degree[a, default: 0] += 1
            degree[b, default: 0] += 1
        }

        // Chain successive mentions instead of creating a clique for common subjects.
        var previous: [String: String] = [:]
        let subjects = await JournalSubjects.index(entries)
        try Task.checkCancellation()
        for (entry, topics) in zip(entries, subjects) {
            for topic in topics {
                if let prior = previous.updateValue(entry.id, forKey: topic) {
                    connect(prior, entry.id, 1, topic)
                }
            }
        }
        for edge in resp?.edges ?? [] {
            connect(edge.a, edge.b, edge.score, nil)
        }
        let nodes = entries.map { entry in
            GraphNode(id: entry.id, title: entry.title,
                      date: Self.dateFormatter.string(from: entry.createdAt),
                      type: entry.type.rawValue, degree: degree[entry.id] ?? 0,
                      timestamp: entry.createdAt.timeIntervalSince1970)
        }
        return JournalGraph(nodes: nodes, links: links, incomplete: !library.isFromServer, localOnly: resp == nil)
    }

    func deleteEntry(journalId: String) async throws {
        let encoded = journalId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? journalId
        try await api.delete(path: "/v1/rag/delete?journalId=\(encoded)")
    }

    // MARK: - Search

    /// Reads the signed-in account. Set by `AppServices`; nil in tests that omit it.
    var accountProvider: (@MainActor () -> String?)?

    var signedInAccountID: String? { accountProvider?() ?? api.modelSettings?.accountID }

    nonisolated static let journalSearchTopK = 50
    nonisolated static let conversationRetrievalTopK = 5

    /// The one Search path: the server ranks chunks (`POST /v1/rag/search`,
    /// journal scope) and returns references only. This device then reads just
    /// the referenced entries in a batch and extracts the matched passages.
    /// There is no local text matching and no whole-library read. A failed or
    /// refused search throws; it is never replaced by other entries.
    func searchJournal(query: String) async throws -> JournalSearchOutcome {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return JournalSearchOutcome(results: []) }
        // Consent is off on this device: explain it, send nothing, change nothing.
        if let aiConsentGuard, !aiConsentGuard() { throw JournalSearchError.consentRequired }
        guard let journals, let coordinator else { throw JournalSearchError.unavailable }
        let owner = signedInAccountID

        let response: RagSearchResponse
        do {
            response = try await ProxyAPIClient.$suppressConsentRecovery.withValue(true) {
                try await coordinator.searchChunks(
                    RagSearchRequest(query: text, topK: Self.journalSearchTopK, scope: .journal)
                )
            }
        } catch {
            throw Self.journalSearchError(from: error)
        }
        guard signedInAccountID == owner else { throw JournalSearchError.accountChanged }
        // `available == false` is a failed search, which is different from no matches.
        guard response.available != false else { throw JournalSearchError.unavailable }

        // Journal search shows entries only. Older servers can still return
        // conversation chunks, which are dropped here.
        let hits = response.hits.filter { IndexingChatRepository.chatId(from: $0.entryId) == nil }
        var seen = Set<String>()
        let ids = hits.map(\.entryId).filter { seen.insert($0).inserted }
        let indexComplete = response.indexComplete ?? true
        guard !ids.isEmpty else { return JournalSearchOutcome(results: [], indexComplete: indexComplete) }

        let entries: [JournalEntry]
        do {
            entries = try await journals.fetchEntries(ids: ids)
        } catch {
            throw JournalSearchError.unavailable
        }
        guard signedInAccountID == owner else { throw JournalSearchError.accountChanged }
        return JournalSearchOutcome(
            results: JournalSearchOutcome.results(from: hits, entries: entries, ownerID: owner),
            indexComplete: indexComplete
        )
    }

    /// 402 is the plan/allowance gate and 403 the consent or access gate; anything else
    /// (offline, timeout, server error) is an unavailable search.
    static func journalSearchError(from error: Error) -> JournalSearchError {
        if let known = error as? JournalSearchError { return known }
        if case AIModelSettingsError.accountChanged = error { return .accountChanged }
        if case ProxyAPIError.httpError(let status, let body) = error {
            if status == 402 { return .planRequired }
            if status == 403 { return body.localizedCaseInsensitiveContains("consent") ? .consentRequired : .restricted }
        }
        return .unavailable
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    /// ~200-char snippet centered on the first query-term match (or the start).
    private static func snippet(from content: String, query: String) -> String {
        let terms = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var matchIndex: String.Index?
        for term in terms where !term.isEmpty {
            if let r = content.range(of: term, options: .caseInsensitive) { matchIndex = r.lowerBound; break }
        }
        let start = matchIndex
            .flatMap { content.index($0, offsetBy: -60, limitedBy: content.startIndex) } ?? content.startIndex
        let end = content.index(start, offsetBy: 200, limitedBy: content.endIndex) ?? content.endIndex
        var s = String(content[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        if start != content.startIndex { s = "…" + s }
        if end != content.endIndex { s += "…" }
        return s
    }

    // MARK: - Daily Report

    private struct DailyReportBody: Encodable { let date: String?; let force: Bool }

    func generateDailyReport(date: String?, force: Bool) async throws -> DailyInsightsReport {
        // ── Model 1 (zero-knowledge) branch ──────────────────────────────────
        // Send the day's writing as PLAINTEXT (`todayText`) plus the client-side
        // RAG `relatedContext` and source ids. The server never decrypts and does
        // NOT persist the report (no DEK), the client stores/ re-encrypts the
        // returned card via the existing mapping. Falls back to the legacy body
        // when off/unavailable.
        //
        // NOTE(manual verification): the day-bounds filter here approximates the
        // server's `dayBounds` (dailyReport.ts) using the profile timezone, and
        // `relatedContext` uses keyword `EntryRetriever` rather than the server's
        // Chroma semantic search. Exact parity of the generated card requires
        // live end-to-end verification against the real API, do not assume it.
        // TODO(1c-D): swap the keyword retriever for on-device embedding search.
        var body: any Encodable = DailyReportBody(date: date, force: force)
        if DevFlags.aiModel1, let journals {
            let profile = await loadProfile()
            let allEntries = (try? await journals.fetchAllEntries()) ?? []
            let timeZone = TimeZone(identifier: profile?.timezone ?? "")
                ?? TimeZone.current
            let reference = Self.referenceDate(for: date, timeZone: timeZone) ?? now()

            let todaysEntries = allEntries.filter {
                Calendar.dayMatches($0.createdAt, reference, in: timeZone) && !$0.excludeFromShare
            }
            let todayIds = Set(todaysEntries.map(\.id))
            var writing = todaysEntries.map(\.content)
            if let chats {
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = timeZone
                if let day = calendar.dateInterval(of: .day, for: reference) {
                    let history = try await chats.fetchAllChatsWithSource()
                    for chat in history.chats where !chat.isTemporary && chat.createdAt < day.end && chat.lastMessageAt >= day.start {
                        try Task.checkCancellation()
                        let messages = try await chats.fetchMessages(chatId: chat.id)
                        writing += TodayWords.userMessages(from: messages, timezone: timeZone, now: reference).map(\.text)
                    }
                }
            }
            let todayText = writing.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .joined(separator: "\n\n")
            // RAG over PAST entries (exclude today's), matched on the day's text.
            // Server semantic search with keyword fallback; `coordinator` is nil
            // only in mocks.
            let pastEntries = allEntries.filter { !$0.excludeFromShare && !todayIds.contains($0.id) }
            let relatedContext = await Model1Requests.journalContext(
                from: pastEntries, query: todayText, now: now(), searcher: coordinator
            )
            body = Model1Requests.DailyReportBody(
                date: date, force: force,
                name: profile?.displayName ?? "",
                todayText: todayText,
                relatedContext: relatedContext,
                sourceEntryIds: todaysEntries.map(\.id)
            )
        }
        var report: DailyInsightsReport = try await api.post(path: "/v1/ai/daily-report", body: body)
        try Task.checkCancellation()
        // `id` is the Firestore document id and is intentionally NOT part of the
        // wire body, so it decodes as "". A day can hold several reports, so mint a
        // unique `{date}_{millis}` id (mirrors the server's doc-id format) before
        // persisting, otherwise `save` writes `document("")`, which Firestore
        // rejects and the card silently never lands in Home's feed.
        if report.id.isEmpty {
            report.id = "\(report.date)_\(Int(now().timeIntervalSince1970 * 1000))"
        }
        // Zero-knowledge path: the server returned the card but did NOT persist it
        // (no DEK), so the client owns persistence, write it so Home's feed reads
        // it back. Best-effort: a save failure must not surface as a generation
        // failure (the card still displays in the report view). Legacy path is
        // dead here (the server route requires `todayText`), but the flag guard
        // keeps this a no-op if it were ever reintroduced.
        if DevFlags.aiModel1, let dailyReports {
            try Task.checkCancellation()
            do { try await dailyReports.save(report) }
            catch { Self.logger.error("daily report persist failed: \(error.localizedDescription, privacy: .public)") }
        }
        return report
    }

    // MARK: - Model 1 helpers

    func buildModel1ChatBody(
        chat: Chat, message: String?, messageId: String?, chats: ChatRepository,
        temporaryHistory: [ChatMessage]? = nil
    ) async throws -> Model1Requests.ChatBody {
        let saved: [ChatMessage]
        if let temporaryHistory {
            guard chat.isTemporary else { throw AIServiceError.unavailable }
            saved = temporaryHistory
        } else {
            guard !chat.isTemporary else { throw AIServiceError.unavailable }
            try await chats.prepareHostedChat(chatId: chat.id)
            saved = try await chats.conversationHistory(chatId: chat.id, interviewId: nil)
        }
        guard message != nil || saved.isEmpty else { throw CancellationError() }
        let history = saved.filter { $0.id != messageId }
        guard let context = try await hostedConversationContext(
            for: chat, message: message, history: history, interview: false
        ) else { throw AIServiceError.unavailable }
        return Model1Requests.ChatBody(
            chatId: chat.id, message: message, name: context.name, bio: context.bio,
            profile: context.profile, history: Model1Requests.historyTurns(from: history, excluding: nil),
            journalContext: context.ragContext, focalEntry: context.focalEntry,
            now: VoiceCallClock.localNowStamp(now()), todayContext: context.todayContext,
            aboutMe: context.aboutMe, memoryContext: context.memoryContext, recentThreads: context.recentThreads,
            opening: message == nil ? true : nil, personaId: context.personaId,
            shareMemories: context.personaId == nil ? nil : (context.personaId == JournalCompanion.aiCloneId ? true : chat.sharesContext),
            shareJournal: context.personaId == nil ? nil : chat.sharesContext,
            shareBiography: context.personaId == nil ? nil : (context.personaId == JournalCompanion.aiCloneId ? true : chat.sharesContext),
            webQuery: context.webQuery
        )
    }

    private func checkAccount(for chat: Chat) throws {
        try Task.checkCancellation()
        if let settings = api.modelSettings, settings.accountID != chat.userId {
            throw AIModelSettingsError.accountChanged
        }
    }

    private func checkConsent() throws {
        if let aiConsentGuard, !aiConsentGuard() {
            throw AIServiceError.unavailable
        }
    }

    /// Other conversations owned by this account: the full list of chat records
    /// (no messages) and the messages of a bounded recent set.
    struct PriorSessions: Sendable {
        var all: [Chat] = []
        var recent: [(Chat, [ChatMessage])] = []
    }

    /// Load a bounded set of other hosted conversations owned by this account.
    private func loadPriorSessions(chats: ChatRepository, excluding current: Chat, loadRecent: Bool = true, validate: AccountGuard) async -> PriorSessions {
        guard (try? validate()) != nil else { return PriorSessions() }
        let allChats = ((try? await chats.fetchAllChatsWithSource().chats) ?? []).filter {
            $0.personaId == nil && $0.userId == current.userId && $0.id != current.id
        }
        guard loadRecent else { return PriorSessions(all: allChats) }
        var pairs: [(Chat, [ChatMessage])] = []
        for chat in allChats.prefix(25) {
            guard (try? validate()) != nil else { break }
            let messages = (try? await chats.fetchMessages(chatId: chat.id)) ?? []
            pairs.append((chat, messages))
        }
        return PriorSessions(all: allChats, recent: pairs)
    }

    private static let voiceRagBudgetSeconds: Double = 1.5
    /// Tighter per-turn voice RAG budget once static call context is cached.
    private static let voiceTurnRagBudgetSeconds: Double = 0.65
    /// Entries read for recent journal context and recent threads. One bounded page.
    private static let recentContextEntryLimit = 30

    private static func isShortConversationalTurn(_ message: String?) -> Bool {
        guard let trimmed = message?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return false }
        if trimmed.contains("?") { return false }
        let words = trimmed.split(whereSeparator: \.isWhitespace)
        return words.count <= 3 && trimmed.count <= 24
    }

    /// Resolve only what the hits reference: journal entries in one batch read,
    /// and prior conversations from the bounded recent set or by their own id.
    /// The current thread and other accounts' items are never resolved.
    private func resolveConversationHits(
        _ refs: [ChunkRef], chat: Chat, known: [JournalEntry], sessions: PriorSessions,
        journals: JournalRepository, chats: ChatRepository
    ) async -> [JournalEntry] {
        let knownById = Dictionary(known.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var resolved: [JournalEntry] = []
        var missing: [String] = []
        var threadIds: [String] = []
        var seen = Set<String>()
        for ref in refs where seen.insert(ref.entryId).inserted {
            if let threadId = IndexingChatRepository.chatId(from: ref.entryId) {
                if threadId != chat.id { threadIds.append(threadId) }
            } else if let entry = knownById[ref.entryId] {
                resolved.append(entry)
            } else {
                missing.append(ref.entryId)
            }
        }
        if !missing.isEmpty {
            resolved += ((try? await journals.fetchEntries(ids: missing)) ?? []).filter { $0.userId == chat.userId }
        }
        var pairs: [(Chat, [ChatMessage])] = []
        for threadId in threadIds {
            if let loaded = sessions.recent.first(where: { $0.0.id == threadId }) {
                pairs.append(loaded)
            } else if let record = sessions.all.first(where: { $0.id == threadId }) {
                pairs.append((record, (try? await chats.fetchMessages(chatId: threadId)) ?? []))
            }
        }
        return resolved + Model1Requests.chatSearchEntries(from: pairs, excludingChatId: chat.id)
    }

    // A second lookup is useful only when the first produced no usable passages.
    // Both attempts, including local decryption, share the caller's deadline.
    private func searchPassages(
        _ tool: TurnSearch, chat: Chat, chats: ChatRepository, journals: JournalRepository,
        validate: AccountGuard
    ) async throws -> String {
        guard let coordinator else { return "Search unavailable." }
        let threads = tool.source == .threads
        let sessions = threads
            ? await loadPriorSessions(chats: chats, excluding: chat, loadRecent: false, validate: validate)
            : PriorSessions()
        for query in tool.queries {
            try Task.checkCancellation()
            try validate()
            let request = RagSearchRequest(
                query: query, topK: Self.conversationRetrievalTopK,
                scope: threads ? .threads : .journal, excludeThreadId: threads ? chat.id : nil
            )
            let response = try await ProxyAPIClient.$retrievalAccount.withValue(chat.userId) {
                try await ProxyAPIClient.$suppressConsentRecovery.withValue(true) {
                    try await coordinator.searchChunks(request)
                }
            }
            try Task.checkCancellation()
            try validate()
            guard response.available != false else { return "Search unavailable." }
            let refs = response.hits.filter { ref in
                let id = IndexingChatRepository.chatId(from: ref.entryId)
                return threads ? id != nil && id != chat.id : id == nil
            }
            guard !refs.isEmpty else { continue }
            let corpus = await resolveConversationHits(
                refs, chat: chat, known: [], sessions: sessions, journals: journals, chats: chats
            )
            try validate()
            let text = Model1Requests.chunkContext(from: corpus, refs: refs)
            if !text.isEmpty { return threads ? "Past conversation excerpts:\n" + text : text }
        }
        return "No usable excerpts found in the index. Do not infer that no records exist."
    }

    // Commands are deterministic. Only likely recall questions need a model decision.
    private func chooseSearch(_ message: String?, chat: Chat) async -> TurnSearch? {
        guard let message else { return nil }
        if let direct = TurnSearch(message) { return direct }
        guard message.utf16.count <= 600,
              message.range(of: #"\b(do you remember|what do you recall|what did (i|we)|when did (i|we)|remind me (about|what|when)|have (i|we) ever)\b"#,
                            options: [.regularExpression, .caseInsensitive]) != nil else { return nil }

        struct Plan: Decodable { let source: String; let query: String? }
        return await Self.withBudget(seconds: 1.2, fallback: Optional<TurnSearch>.none) { [api] in
            try? await ProxyAPIClient.$retrievalAccount.withValue(chat.userId) {
                try await ProxyAPIClient.$suppressConsentRecovery.withValue(true) {
                    let plan: Plan = try await api.post(
                        path: "/v1/ai/voice-turn/search-plan", body: ["chatId": chat.id, "message": message]
                    )
                    guard let query = plan.query, !query.isEmpty, query.utf16.count <= 300,
                          message.contains(query) else { return nil }
                    switch plan.source {
                    case "journal": return TurnSearch(source: .journal, query: query)
                    case "threads": return TurnSearch(source: .threads, query: query)
                    case "memories": return TurnSearch(source: .memories, query: query)
                    default: return nil
                    }
                }
            }
        }
    }

    func hostedConversationContext(
        for chat: Chat, message: String?, history: [ChatMessage], interview: Bool
    ) async throws -> VoiceCallContext? {
        // Optional personalization must not hold an ordinary greeting behind
        // a slow profile stream or journal page. Preserve focused calls and interviews.
        guard chat.kind == .voice, message == nil, !interview, chat.interviewId == nil,
              chat.journalId == nil, chat.mirrorId == nil else {
            return try await loadConversationContext(for: chat, message: message, history: history, interview: interview)
        }
        let revision = try conversationAccountGuard?(chat.userId)
        try checkAccount(for: chat)
        try checkConsent()
        // Race the profile independently so a slow journal or biography cannot
        // discard an already available portrait at the greeting deadline.
        // Give local personalization a brief head start. Both reads share
        // the same budget and run concurrently with voice preparation.
        let openingBudget = 0.25
        let provider = chat.personaId == nil && DevFlags.aiModel1 ? regularMemoryProvider : nil
        let timestamp = now()
        async let portrait = Self.withBudget(seconds: openingBudget, fallback: RegularMemory()) {
            guard let provider else { return RegularMemory() }
            return await provider(nil, timestamp)
        }
        let minimal = VoiceCallContext(name: "", bio: "", profile: [:], todayContext: "", ragContext: "",
                                       focalEntry: nil, personaId: chat.personaId, companionSharing: chat.sharesContext)
        let result: Result<VoiceCallContext?, Error> = await Self.withBudget(
            seconds: openingBudget, fallback: .success(minimal)
        ) {
            do {
                return .success(try await self.loadConversationContext(for: chat, message: nil, history: history, interview: false, separatePortrait: provider != nil))
            } catch { return .failure(error) }
        }
        var context = try result.get()
        let ready = await portrait
        try Task.checkCancellation()
        try revision?()
        try checkAccount(for: chat)
        try checkConsent()
        context?.aboutMe = ready.aboutMe
        return context
    }

    private func loadConversationContext(
        for chat: Chat, message: String?, history: [ChatMessage], interview: Bool, separatePortrait: Bool = false
    ) async throws -> VoiceCallContext? {
        let guardRevision = try conversationAccountGuard?(chat.userId)
        let validate: AccountGuard = {
            try guardRevision?()
            try self.checkAccount(for: chat)
            try self.checkConsent()
        }
        try validate()
        guard let chats else { throw AIServiceError.unavailable }
        guard !(chat.id.hasPrefix("companion-") || chat.isTemporary) || chat.personaId != nil else {
            throw AIServiceError.unavailable
        }
        if let message, let command = TurnSearch(message), command.source == .web {
            return VoiceCallContext(name: "", bio: "", profile: [:], todayContext: "", ragContext: "",
                                    focalEntry: nil, personaId: chat.personaId,
                                    companionSharing: chat.sharesContext, webQuery: command.query)
        }
        let isAiClone = chat.personaId == JournalCompanion.aiCloneId
        if let id = chat.personaId, !chat.sharesContext, !isAiClone {
            return VoiceCallContext(name: "", bio: "", profile: [:], todayContext: "", ragContext: "",
                                    focalEntry: nil, personaId: id)
        }
        let stored = chat
        guard DevFlags.aiModel1, let journals, let profiles else {
            if chat.personaId != nil { throw AIServiceError.unavailable }
            return nil
        }
        let timestamp = now()
        // Explicit requests use only the requested source, without recent entries or biography.
        if stored.personaId == nil, !interview, stored.interviewId == nil, let tool = await chooseSearch(message, chat: stored) {
            try Task.checkCancellation()
            try validate()
            // A normal recall question can be routed to search automatically.
            // Only an explicit command restricts that turn to a single source.
            let automatic = message.flatMap { TurnSearch($0) } == nil && tool.source != .web
            let provider = automatic ? regularMemoryProvider : nil
            async let background = Self.withBudget(seconds: Self.voiceRagBudgetSeconds, fallback: RegularMemory()) {
                guard let provider else { return RegularMemory() }
                guard !Task.isCancelled, (try? await validate()) != nil else { return RegularMemory() }
                return await provider(tool.source == .memories ? tool.query : nil, timestamp)
            }
            let evidence = await Self.withBudget(seconds: Self.voiceRagBudgetSeconds, fallback: "Search unavailable.") {
                do {
                    try await validate()
                    switch tool.source {
                    case .web:
                        return ""
                    case .memories:
                        if provider != nil { return "No matching saved memories available." }
                        guard let lookup = await self.memorySearch else { return "Memory search unavailable." }
                        let matches = try await lookup(tool.query, timestamp)
                        return matches ?? "No matching saved memories available."
                    case .journal, .threads:
                        return try await self.searchPassages(tool, chat: stored, chats: chats,
                                                             journals: journals, validate: validate)
                    }
                } catch { return "Search unavailable." }
            }
            let snapshot = await background
            try Task.checkCancellation()
            try validate()
            return VoiceCallContext(
                name: "", bio: "", profile: [:], todayContext: "",
                ragContext: tool.source == .memories ? "" : evidence, focalEntry: nil,
                aboutMe: snapshot.aboutMe,
                memoryContext: tool.source == .memories ? (snapshot.related ?? evidence) : nil,
                webQuery: tool.source == .web ? tool.query : nil
            )
        }
        try Task.checkCancellation()
        try validate()
        let shareMemories = isAiClone ? true : true
        let shareJournal = isAiClone ? chat.sharesContext : true

        // Reuse the static per-call snapshot on follow-up voice turns so we do not
        // re-decrypt profile, 30 journal entries and 25 prior chats on every turn.
        let cachedSnapshot: VoiceCallStaticSnapshot? = (
            chat.kind == .voice && !interview && stored.interviewId == nil && message != nil &&
            voiceStaticSnapshot?.chatId == chat.id && voiceStaticSnapshot?.userId == chat.userId
        ) ? voiceStaticSnapshot : nil

        let profile: UserProfile?
        if let cachedSnapshot {
            profile = cachedSnapshot.profile
        } else {
            let profileValue = await firstEmission(profiles.profile()).flatMap { $0 }
            try validate()
            profile = profileValue?.id == chat.userId ? profileValue : nil
        }
        let name = profile?.displayName ?? ""
        if interview || stored.interviewId != nil {
            return VoiceCallContext(name: name, bio: "", profile: [:], todayContext: "", ragContext: "", focalEntry: nil)
        }

        let followUpQuery = message.map { Model1Requests.conversationQuery(message: $0, history: history) }
        let skipDynamicRag = cachedSnapshot != nil && Self.isShortConversationalTurn(message)
        let turnRagBudget = cachedSnapshot != nil ? Self.voiceTurnRagBudgetSeconds : Self.voiceRagBudgetSeconds

        let memoryProvider = memoryContextProvider
        let portraitProvider = clonePortraitProvider
        let regular = chat.personaId == nil ? regularMemoryProvider : nil
        async let memory: RegularMemory = {
            if isAiClone {
                if let cached = cachedSnapshot?.baseMemory { return cached }
                return await Self.withBudget(seconds: turnRagBudget, fallback: RegularMemory()) {
                    guard (try? await validate()) != nil else { return RegularMemory() }
                    let portrait = await portraitProvider?(timestamp)
                    if let portrait, !portrait.isEmpty { return RegularMemory(related: portrait) }
                    return RegularMemory(related: await memoryProvider?(followUpQuery, timestamp))
                }
            }
            if skipDynamicRag, let cached = cachedSnapshot?.baseMemory { return cached }
            return await Self.withBudget(seconds: turnRagBudget, fallback: cachedSnapshot?.baseMemory ?? RegularMemory()) {
                guard !separatePortrait, shareMemories, (try? await validate()) != nil else { return RegularMemory() }
                if let regular { return await regular(followUpQuery, timestamp) }
                let value = await memoryProvider?(followUpQuery, timestamp)
                guard (try? await validate()) != nil else { return RegularMemory() }
                return RegularMemory(related: value)
            }
        }()

        let entries: [JournalEntry]
        let focalEntry: String?
        let recentText: String
        let todayContext: String
        let sessions: PriorSessions
        let recentThreads: String?

        if let cachedSnapshot {
            entries = cachedSnapshot.entries
            focalEntry = cachedSnapshot.focalEntry
            recentText = cachedSnapshot.recentText
            todayContext = cachedSnapshot.todayContext
            sessions = cachedSnapshot.priorSessions
            recentThreads = cachedSnapshot.recentThreads
        } else {
            async let priorSessions = Self.withBudget(seconds: Self.voiceRagBudgetSeconds, fallback: PriorSessions()) {
                guard shareJournal else { return PriorSessions() }
                return await self.loadPriorSessions(chats: chats, excluding: stored, validate: validate)
            }
            // Bounded recent context: one page of the newest entries, never the library.
            entries = shareJournal
                ? ((try? await journals.entries(after: nil, limit: Self.recentContextEntryLimit)) ?? [])
                    .filter { $0.userId == chat.userId }
                : []
            try validate()
            if !shareJournal {
                focalEntry = nil
            } else if let mirrorId = stored.mirrorId {
                focalEntry = await mirrorFocalProvider?(mirrorId)
            } else if let journalId = stored.journalId {
                if let recent = entries.first(where: { $0.id == journalId }) {
                    focalEntry = recent.content
                } else {
                    focalEntry = ((try? await journals.fetchEntries(ids: [journalId])) ?? [])
                        .first { $0.id == journalId && $0.userId == chat.userId }?.content
                }
            } else {
                focalEntry = nil
            }
            try validate()
            let recent = entries.sorted { $0.createdAt > $1.createdAt }.prefix(3)
            recentText = recent.map(\.content).joined(separator: "\n")
            todayContext = shareJournal ? Model1Requests.fullJournalContext(from: Array(recent)) : ""
            sessions = await priorSessions
            recentThreads = shareJournal
                ? Model1Requests.recentThreads(
                    from: entries + Model1Requests.chatSearchEntries(from: sessions.recent, recentUserTurnOnly: true), now: timestamp
                )
                : nil
        }

        let query = followUpQuery ?? Model1Requests.conversationQuery(message: nil, history: [], openingContext: focalEntry ?? recentText)
        try validate()
        // Retrieved passages come only from the server chunk search, resolved by
        // reference. A slow, failed or refused search leaves them out: there is no
        // local text matching and no whole-library read to stand in for it.
        let retrieved: String?
        if !shareJournal || skipDynamicRag || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || coordinator == nil {
            retrieved = nil
        } else {
            let search = Task<[ChunkRef], Never> {
                guard let searcher = self.coordinator, (try? validate()) != nil else { return [] }
                let request = RagSearchRequest(
                    query: query, topK: Self.conversationRetrievalTopK,
                    scope: .conversation, excludeThreadId: stored.id
                )
                let response = try? await ProxyAPIClient.$retrievalAccount.withValue(stored.userId) {
                    try await ProxyAPIClient.$suppressConsentRecovery.withValue(true) {
                        try await searcher.searchChunks(request)
                    }
                }
                guard let response, response.available != false else { return [] }
                let currentThread = IndexingChatRepository.vectorId(for: stored.id)
                return response.hits.filter { $0.entryId != currentThread }
            }
            defer { search.cancel() }
            retrieved = await Self.withBudget(seconds: turnRagBudget, fallback: nil) {
                let refs = await search.value
                guard !refs.isEmpty, (try? await validate()) != nil else { return nil }
                let corpus = await self.resolveConversationHits(
                    refs, chat: stored, known: entries, sessions: sessions, journals: journals, chats: chats
                )
                guard (try? await validate()) != nil else { return nil }
                let matched = Model1Requests.chunkContext(from: corpus, refs: refs)
                return matched.isEmpty ? nil : matched
            }
        }
        try validate()
        let rag = retrieved ?? ""
        let memoryContext = await memory
        try validate()
        if chat.kind == .voice && cachedSnapshot == nil {
            voiceStaticSnapshot = VoiceCallStaticSnapshot(
                chatId: chat.id,
                userId: chat.userId,
                profile: profile,
                entries: entries,
                recentText: recentText,
                todayContext: todayContext,
                focalEntry: focalEntry,
                priorSessions: sessions,
                recentThreads: recentThreads,
                baseMemory: memoryContext
            )
        }
        return VoiceCallContext(
            name: name, bio: profile?.biography ?? "",
            profile: profile.map { Model1Requests.profileFields(from: $0.details) } ?? [:],
            // Keep the wire key compatible with existing chat and voice routes.
            todayContext: todayContext,
            ragContext: rag, focalEntry: focalEntry,
            aboutMe: memoryContext.aboutMe, memoryContext: memoryContext.related,
            recentThreads: (shareMemories && shareJournal) ? recentThreads : nil,
            personaId: chat.personaId, companionSharing: chat.sharesContext
        )
    }

    /// A non-cooperative Firestore request may finish after the deadline. Cancel
    /// its task immediately so session traversal stops before making another read.
    private static func withBudget<T: Sendable>(
        seconds: Double, fallback: T, operation: @escaping @Sendable () async -> T
    ) async -> T {
        let (values, continuation) = AsyncStream<T>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let work = Task {
            continuation.yield(await operation())
            continuation.finish()
        }
        let timer = Task {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            continuation.yield(fallback)
            continuation.finish()
        }
        defer {
            work.cancel()
            timer.cancel()
            continuation.finish()
        }
        var iterator = values.makeAsyncIterator()
        return await iterator.next() ?? fallback
    }

    /// UserDefaults latch: the one-time server-RAG migration backfill has completed.
    /// Bump the suffix if the server index is ever wiped and the whole corpus must
    /// be re-shipped.
    static let serverBackfillDoneKey = "ll-server-rag-backfilled-v2"

    /// UserDefaults progress set: entry ids already shipped during the current
    /// backfill version, so an interrupted or partial run resumes instead of
    /// restarting from entry 1.
    static let serverBackfillProgressKey = "ll-server-rag-backfilled-v2-done-ids"

    /// One-time migration: ship the entire local corpus to the server index (with
    /// each entry's real day). New entries index themselves via
    /// `IndexingJournalRepository` on save/edit, so this runs once per latch
    /// version, and is a no-op for confirmed empty corpora and after it succeeds.
    /// Resumable and best-effort: per-entry failures are logged and skipped while
    /// completed ids persist so the next launch retries only remaining entries.
    func warmSemanticIndex() async {
        await warmSemanticIndex(defaults: .standard)
    }

    func warmSemanticIndex(defaults: UserDefaults) async {
        guard DevFlags.aiModel1, let coordinator, let journals else { return }
        guard !defaults.bool(forKey: Self.serverBackfillDoneKey) else { return }

        let entries: [JournalEntry]
        let isFromServer: Bool
        do {
            (entries, isFromServer) = try await journals.fetchAllEntriesWithSource()
        } catch {
            Self.logger.error("server-RAG backfill fetch failed (will retry next launch): \(error.localizedDescription, privacy: .public)")
            return
        }

        guard isFromServer else {
            Self.logger.notice("server-RAG backfill deferred: entry list is not yet server-confirmed")
            return
        }

        guard !entries.isEmpty else {
            defaults.set(true, forKey: Self.serverBackfillDoneKey)
            defaults.removeObject(forKey: Self.serverBackfillProgressKey)
            return
        }

        var completedIds = Set(defaults.stringArray(forKey: Self.serverBackfillProgressKey) ?? [])
        let pending = entries.filter { !completedIds.contains($0.id) }
        Self.logger.notice("server-RAG backfill v2 starting: \(pending.count, privacy: .public) pending of \(entries.count, privacy: .public) entries")

        var indexed = 0
        var failed = 0
        for entry in pending {
            if Task.isCancelled {
                Self.logger.notice("server-RAG backfill v2 cancelled after \(indexed, privacy: .public) entries; will resume next launch")
                return
            }
            do {
                try await coordinator.indexEntry(id: entry.id, text: entry.content, createdAt: entry.createdAt)
                completedIds.insert(entry.id)
                indexed += 1
                defaults.set(Array(completedIds), forKey: Self.serverBackfillProgressKey)
            } catch {
                failed += 1
                Self.logger.error("server-RAG backfill v2 entry failed (\(entry.id, privacy: .private)): \(error.localizedDescription, privacy: .public)")
            }
        }

        if failed == 0 {
            defaults.set(true, forKey: Self.serverBackfillDoneKey)
            defaults.removeObject(forKey: Self.serverBackfillProgressKey)
            Self.logger.notice("server-RAG backfill v2 complete: indexed \(indexed, privacy: .public) entries (\(entries.count, privacy: .public) total)")
        } else {
            Self.logger.error("server-RAG backfill v2 finished with \(failed, privacy: .public) failures (\(indexed, privacy: .public) indexed); remaining entries will retry next launch")
        }
    }

    /// First emission of the injected profile stream, or nil when there is no
    /// profiles repository / no profile yet.
    private func loadProfile() async -> UserProfile? {
        guard let profiles else { return nil }
        return await firstEmission(profiles.profile()).flatMap { $0 }
    }

    /// Returns the first value emitted by an `AsyncStream`, then lets it terminate.
    private func firstEmission<T>(_ stream: AsyncStream<T>) async -> T? {
        for await value in stream { return value }
        return nil
    }

    /// Local noon on `dateArg` ("yyyy-MM-dd") in `timeZone`, mirroring the
    /// server's `new Date(`${dateArg}T12:00:00`)`. Nil for a nil/malformed arg.
    private static func referenceDate(for dateArg: String?, timeZone: TimeZone) -> Date? {
        guard let dateArg else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return formatter.date(from: "\(dateArg)T12:00:00")
    }
}

// MARK: - User facts

extension ProxyAIService: UserFactExtracting {
    /// Zero-knowledge: `request` is PLAINTEXT built on device by `UserFactPlanner`; the
    /// server extracts and forgets. The caller applies, encrypts and stores the result.
    func extractUserFacts(_ request: UserFactsRequest) async throws -> UserFactsResponse {
        try await api.post(path: "/v1/ai/user-facts", body: request)
    }
}

private extension Calendar {
    /// True when `a` and `b` fall on the same calendar day in `timeZone`.
    static func dayMatches(_ a: Date, _ b: Date, in timeZone: TimeZone) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.isDate(a, inSameDayAs: b)
    }
}

/// Only an explicit command in the current user turn can request an external search.
/// History, retrieved text and model output never enter this parser.
private struct TurnSearch: Sendable {
    enum Source: Sendable { case journal, threads, memories, web }
    let source: Source
    let query: String

    init(source: Source, query: String) {
        self.source = source
        self.query = query
    }

    init?(_ message: String) {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let commands: [(Source, String)] = [
            (.web, #"(?:search (?:the )?(?:web|internet|online)|look online|web search)"#),
            (.journal, #"search (?:my )?(?:journal entries|journals?)"#),
            (.threads, #"search (?:my |our )?(?:past |previous )?(?:chats|calls|conversations)"#),
            (.memories, #"search (?:(?:my|your|saved) )?(?:memories|memory)"#)
        ]
        for (source, command) in commands {
            let pattern = #"^(?:(?:can|could) you )?(?:please )?"# + command + #"(?: for| about)?(?:[:,] *| +)"#
            guard let range = text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) else { continue }
            let query = String(text[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            guard !query.isEmpty, query.count <= 300, !query.contains(where: \.isNewline) else { return nil }
            self.source = source
            self.query = query
            return
        }
        return nil
    }

    var queries: [String] {
        let terms = EntryRetriever.tokenize(query).filter { !["the", "a", "an", "about", "my", "our", "in", "on", "for", "and"].contains($0) }
        let shorter = terms.joined(separator: " ")
        return !terms.isEmpty && terms.count < query.split(whereSeparator: \.isWhitespace).count
            ? [query, shorter] : [query]
    }
}
