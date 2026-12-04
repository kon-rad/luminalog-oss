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
    /// ~2.4 MB — well under the server's 25 MB `/transcribe-clip` cap, with margin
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
    /// rank RAG context via `/v1/rag/search`, with a keyword fallback. Nil in mocks.
    private let coordinator: SemanticIndexCoordinating?
    /// Builds the voice memory context (current user facts) in the given timezone.
    /// Set by `AppServices` after construction; nil in mock wiring.
    var openingMemoryContextProvider: (@MainActor @Sendable () async -> String?)?
    var memoryContextProvider: (@MainActor @Sendable () async -> String?)?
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
    /// re-encryption via the existing chat repository — hence this flips to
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
        /// First prompt's text — always present; the single-prompt fallback.
        let text: String?
    }

    private struct DailyMirrorResponse: Decodable {
        let morning: String?
        let afternoon: String?
        let evening: String?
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
        // ── Model 1 (zero-knowledge) branch — flag flips ON at the 1d cutover ──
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
        // Older server: only a single `text` — wrap it so the carousel still renders.
        if let text = response.text, !text.isEmpty {
            return [DailyPromptItem(area: "Reflection", text: text)]
        }
        return []
    }

    /// Gathers the last seven days of decrypted entries plus the decrypted profile
    /// and asks the server for today's three Mirror Echoes. Zero-knowledge:
    /// everything on the wire is plaintext the device decrypted, and the server
    /// persists none of it. Returns an all-nil batch when the week holds no
    /// entries, which the coordinator treats as "nothing to schedule" rather
    /// than an error.
    func generateMirrorEchoes(previousMirrors: [String]) async throws -> GeneratedMirrorEchoes {
        let empty = GeneratedMirrorEchoes(morning: nil, afternoon: nil, evening: nil)
        guard let journals else { return empty }
        guard let since = Calendar(identifier: .gregorian)
            .date(byAdding: .day, value: -7, to: now()) else { return empty }

        let recent = await firstEmission(journals.recentEntries(limit: 60)) ?? []
        let sources = Model1Requests.mirrorSources(from: recent, since: since)
        guard !sources.isEmpty else { return empty }

        let profile = await loadProfile()
        let dateFormatter = DateFormatter()
        dateFormatter.calendar = Calendar(identifier: .gregorian)
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.timeZone = TimeZone(identifier: profile?.timezone ?? "") ?? .current
        dateFormatter.dateFormat = "yyyy-MM-dd"
        let body = Model1Requests.DailyMirrorBody(
            entries: Model1Requests.encouragementEntries(from: recent, since: since),
            previousMirrors: Array(previousMirrors.prefix(12)),
            localDate: dateFormatter.string(from: now())
        )
        let response: DailyMirrorResponse =
            try await api.post(path: "/v1/ai/daily-mirror", body: body)
        return GeneratedMirrorEchoes(
            morning: response.morning, afternoon: response.afternoon, evening: response.evening,
            sources: sources, prompt: response.prompt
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

    private func streamChatTurn(
        chatId: String, message: String?, messageId: String?,
        onPromptDetails: @escaping @MainActor @Sendable (PromptDetails) -> Void
    ) -> AsyncThrowingStream<String, Error> {
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    // ── Model 1 (zero-knowledge) branch ─────────────────────────
                    // Build every piece of context as PLAINTEXT on device (bio,
                    // profile, decrypted chat history, client-side RAG
                    // `journalContext`, focal entry) and POST it. The server never
                    // decrypts and — critically — does NOT persist the messages on
                    // this path; `ChatViewModel` persists + re-encrypts both sides
                    // client-side because `persistsChatReplies` is false when the
                    // flag is on. Flag flips ON at the 1d cutover.
                    guard let chats else { throw LocalConversationError.unavailable }
                    try await chats.requireHostedChat(id: chatId)
                    let body: any Encodable
                    if DevFlags.aiModel1, let journals, let profiles {
                        body = try await self.buildModel1ChatBody(
                            chatId: chatId, message: message, messageId: messageId,
                            journals: journals, profiles: profiles, chats: chats
                        )
                    } else if let message {
                        body = ChatBody(chatId: chatId, message: message)
                    } else {
                        body = OpeningBody(chatId: chatId)
                    }

                    try await chats.requireHostedChat(id: chatId)
                    try Task.checkCancellation()
                    let events = self.api.streamEvents(path: "/v1/ai/chat", body: body)
                    for try await payload in events {
                        try Task.checkCancellation()
                        // Server sends JSON chunks `{"delta": "..."}`;
                        // fall back to raw text for plain SSE payloads.
                        if let data = payload.data(using: .utf8),
                           let chunk = try? JSONDecoder().decode(ChatDelta.self, from: data) {
                            if let delta = chunk.delta, !delta.isEmpty {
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
        try? await api.post(path: "/v1/rag/index", body: JournalIdBody(journalId: journalId))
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
            // upload of the original — the server accepts it when it's under the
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
    /// returns entry-id node + edge lists; nodes that aren't in the local corpus
    /// (e.g. just deleted) are dropped.
    private struct ServerGraphResponse: Decodable {
        let nodes: [String]
        let edges: [Edge]
        struct Edge: Decodable { let a: String; let b: String; let score: Double }
    }

    func journalGraph() async throws -> JournalGraph {
        let resp: ServerGraphResponse = try await api.post(path: "/v1/rag/graph", body: EmptyBody())
        let entries = (try? await journals?.fetchAllEntries()) ?? []
        let byId = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        var degree: [String: Int] = [:]
        var links: [GraphLink] = []
        for edge in resp.edges where byId[edge.a] != nil && byId[edge.b] != nil {
            links.append(GraphLink(source: edge.a, target: edge.b, value: edge.score))
            degree[edge.a, default: 0] += 1
            degree[edge.b, default: 0] += 1
        }
        let nodes = resp.nodes.compactMap { id -> GraphNode? in
            guard let entry = byId[id] else { return nil }
            return GraphNode(
                id: entry.id,
                title: entry.title,
                date: Self.dateFormatter.string(from: entry.updatedAt),
                type: entry.type.rawValue,
                degree: degree[entry.id] ?? 0
            )
        }
        return JournalGraph(nodes: nodes, links: links)
    }

    func deleteEntry(journalId: String) async throws {
        let encoded = journalId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? journalId
        try await api.delete(path: "/v1/rag/delete?journalId=\(encoded)")
    }

    // MARK: - Search

    private struct SearchBody: Encodable {
        let query: String
    }

    private struct SearchResponse: Decodable {
        let results: [SearchResult]
    }

    func searchKeyword(query: String) async throws -> [SearchResult] {
        // ── Model 1 (zero-knowledge) branch ──────────────────────────────────
        // The server can't decrypt a migrated user's entries, so keyword search runs
        // ON DEVICE over the client's own decrypted entries. Falls back to the legacy
        // server search when the flag is off / deps are unavailable.
        if DevFlags.aiModel1, let journals {
            return Self.onDeviceKeywordResults(query: query, entries: try await journals.fetchAllEntries())
        }
        let response: SearchResponse = try await api.post(
            path: "/v1/rag/search/keyword",
            body: SearchBody(query: query)
        )
        return response.results
    }

    func searchSemantic(query: String) async throws -> [SearchResult] {
        // ── Model 1 (zero-knowledge) branch ──────────────────────────────────
        // Server semantic search (`/v1/rag/search` → entry ids), resolved against the
        // local decrypted corpus. Falls back to on-device keyword search when the
        // server returns nothing, so results never depend on the server decrypting.
        if DevFlags.aiModel1, let journals {
            if let coordinator {
                let ids = try await coordinator.search(query: query, k: 50)
                if !ids.isEmpty {
                    let entries = try await journals.fetchAllEntries()
                    let byId = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                    let ordered = ids.compactMap { byId[$0] }
                    if !ordered.isEmpty {
                        let n = ordered.count
                        return ordered.enumerated().map { index, entry in
                            Self.searchResult(from: entry, query: query, score: Double(n - index) / Double(n))
                        }
                    }
                }
            }
            // Index not ready → on-device keyword fallback (matches only).
            return Self.onDeviceKeywordResults(query: query, entries: try await journals.fetchAllEntries())
        }
        let response: SearchResponse = try await api.post(
            path: "/v1/rag/search/semantic",
            body: SearchBody(query: query)
        )
        return response.results
    }

    /// On-device keyword search: keep ONLY entries that actually contain a query token
    /// (unlike `EntryRetriever.topK`, whose recency boost would return recent entries for
    /// a zero-match query — right for RAG context, wrong for user search), then rank +
    /// map. Empty query → no results.
    private static func onDeviceKeywordResults(query: String, entries: [JournalEntry]) -> [SearchResult] {
        let queryTerms = Set(EntryRetriever.tokenize(query))
        guard !queryTerms.isEmpty else { return [] }
        let matching = entries.filter { entry in
            let entryTerms = Set(EntryRetriever.tokenize(entry.title))
                .union(EntryRetriever.tokenize(entry.content))
            return !queryTerms.isDisjoint(with: entryTerms)
        }
        let ranked = EntryRetriever().topK(50, matching: query, in: matching, now: Date())
        return ranked.map { searchResult(from: $0, query: query, score: 0.0) }
    }

    /// Build a `SearchResult` from a decrypted on-device entry (Model-1 search).
    private static func searchResult(from entry: JournalEntry, query: String, score: Double) -> SearchResult {
        SearchResult(
            journalId: entry.id,
            title: entry.title,
            type: entry.type,
            date: dateFormatter.string(from: entry.updatedAt),
            snippet: snippet(from: entry.content, query: query),
            score: score
        )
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
        // NOT persist the report (no DEK) — the client stores/ re-encrypts the
        // returned card via the existing mapping. Falls back to the legacy body
        // when off/unavailable.
        //
        // NOTE(manual verification): the day-bounds filter here approximates the
        // server's `dayBounds` (dailyReport.ts) using the profile timezone, and
        // `relatedContext` uses keyword `EntryRetriever` rather than the server's
        // Chroma semantic search. Exact parity of the generated card requires
        // live end-to-end verification against the real API — do not assume it.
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
            let todayText = todaysEntries.map(\.content).filter { !$0.isEmpty }.joined(separator: "\n\n")
            // RAG over PAST entries (exclude today's), matched on the day's text.
            // Server semantic search with keyword fallback; `coordinator` is nil
            // only in mocks.
            let pastEntries = allEntries.filter { !todayIds.contains($0.id) }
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
        // persisting — otherwise `save` writes `document("")`, which Firestore
        // rejects and the card silently never lands in Home's feed.
        if report.id.isEmpty {
            report.id = "\(report.date)_\(Int(now().timeIntervalSince1970 * 1000))"
        }
        // Zero-knowledge path: the server returned the card but did NOT persist it
        // (no DEK), so the client owns persistence — write it so Home's feed reads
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

    /// Builds the Model-1 chat request body by gathering PLAINTEXT context from
    /// the injected repositories. Best-effort: missing pieces default to empty so
    /// a valid body is always produced (the flag is set deliberately).
    private func buildModel1ChatBody(
        chatId: String,
        message: String?,
        messageId: String?,
        journals: JournalRepository,
        profiles: ProfileRepository,
        chats: ChatRepository
    ) async throws -> Model1Requests.ChatBody {
        let profile = await firstEmission(profiles.profile()).flatMap { $0 }
        let recentMessages = try await chats.conversationHistory(chatId: chatId, interviewId: nil)
        guard message != nil || recentMessages.isEmpty else { throw CancellationError() }
        let history = Model1Requests.historyTurns(from: recentMessages, excluding: messageId)

        // Match the legacy RAG query: current message + last two assistant turns.
        let assistantContext = history
            .filter { $0.role == MessageRole.assistant.rawValue }
            .suffix(2)
            .map(\.content)
            .joined(separator: " ")
        let ragQuery = [message, assistantContext].compactMap { $0 }.joined(separator: " ").suffix(2000)

        let entries = (try? await journals.fetchAllEntries()) ?? []
        let sessions = await loadPriorSessions(chats: chats, excludingChatId: chatId)
        let searchableCorpus = entries + Model1Requests.chatSearchEntries(from: sessions)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let todays = entries
            .filter { calendar.isDateInToday($0.createdAt) }
            .sorted { $0.createdAt > $1.createdAt }
        let todayContext = Model1Requests.format(todays, snippetChars: 1000, dateStyle: .dateTimeLocal)
        let recentThreads = Model1Requests.recentThreads(from: entries + Model1Requests.chatSearchEntries(from: sessions, recentUserTurnOnly: true), now: now())

        // Memory context (user facts) with the same fail-soft budget as voice calls.
        let memoryProvider = message == nil ? openingMemoryContextProvider : memoryContextProvider
        let memoryContext = await Self.withBudget(
            seconds: Self.voiceRagBudgetSeconds, fallback: nil
        ) {
            await memoryProvider?()
        }

        // Server semantic search (chunk-level) with keyword fallback over journal entries
        // and past chats/calls; `coordinator` is nil only in mocks.
        let journalContext = await Model1Requests.journalContext(
            from: searchableCorpus, query: String(ragQuery), now: now(), searcher: coordinator
        )

        // Focal context: the Mirror reflection or the entry this chat was launched from.
        var focalEntry: String?
        let chat = await firstEmission(chats.chats())?.first(where: { $0.id == chatId })
        if let mirrorId = chat?.mirrorId {
            focalEntry = await mirrorFocalProvider?(mirrorId)
        } else if let journalId = chat?.journalId {
            focalEntry = entries.first(where: { $0.id == journalId })?.content
        }

        return Model1Requests.ChatBody(
            chatId: chatId,
            message: message,
            name: profile?.displayName ?? "",
            bio: profile?.biography ?? "",
            profile: profile.map { Model1Requests.profileFields(from: $0.details) } ?? [:],
            history: history,
            journalContext: journalContext,
            focalEntry: focalEntry,
            now: VoiceCallClock.localNowStamp(now()),
            todayContext: todayContext.isEmpty ? nil : todayContext,
            memoryContext: memoryContext,
            recentThreads: recentThreads,
            opening: message == nil ? true : nil
        )
    }

    /// Loads decrypted past chats and voice calls as searchable RAG records (best-effort).
    private func loadPriorSessions(
        chats: ChatRepository?,
        excludingChatId: String? = nil,
        limit: Int = 25
    ) async -> [(Chat, [ChatMessage])] {
        guard let chats else { return [] }
        let allChats = (try? await chats.fetchAllChatsWithSource().chats) ?? []
        let recentChats = allChats.lazy.filter { $0.localModelID == nil }.prefix(limit)
        var pairs: [(Chat, [ChatMessage])] = []
        pairs.reserveCapacity(recentChats.count)
        for chat in recentChats {
            if let excludingChatId, chat.id == excludingChatId { continue }
            let msgs = (try? await chats.fetchMessages(chatId: chat.id)) ?? []
            pairs.append((chat, msgs))
        }
        return pairs
    }

    /// Seconds allotted to the PAST-entries semantic search (`coordinator.search`, a
    /// `/v1/rag/search` round trip) before it's given up on. Matches the server's own
    /// per-turn `RAG_BUDGET_MS` (`vapi.ts`) for the same class of network call.
    private static let voiceRagBudgetSeconds: Double = 1.5

    /// Builds the Model-1 voice-call context: profile + focal/today's entries (fast,
    /// local-only lookups) plus a best-effort semantic search over PAST entries, so it
    /// can be sent with each voice turn. Mirrors `buildModel1ChatBody`.
    ///
    /// The PAST-entries search is a network round trip (`ServerSemanticIndex` →
    /// `/v1/rag/search`) and is bounded to `voiceRagBudgetSeconds`: a slow/cold search
    /// degrades only `ragContext` to empty, and never delays or drops `focalEntry` /
    /// `todayContext`, which need no network at all. Previously the entire function was
    /// raced against a single hard deadline by the caller, so a slow search silently
    /// discarded the focal entry too, along with everything else.
    func voiceCallContext(chatId: String?, journalId: String?) async throws -> VoiceCallContext? {
        if let chatId {
            guard let chats else { throw LocalConversationError.unavailable }
            try await chats.requireHostedChat(id: chatId)
        }
        guard DevFlags.aiModel1, let journals, let profiles else { return nil }
        let profile = await firstEmission(profiles.profile()).flatMap { $0 }
        let entries = (try? await journals.fetchAllEntries()) ?? []
        let focal = journalId.flatMap { id in entries.first(where: { $0.id == id }) }
        var mirrorFocal: String?
        if let chatId, let chats,
           let mirrorId = await firstEmission(chats.chats())?.first(where: { $0.id == chatId })?.mirrorId {
            mirrorFocal = await mirrorFocalProvider?(mirrorId)
        }

        // Voice memory context (user facts): cached docs only, bounded like RAG so a slow
        // Firestore read can never delay the call.
        let memoryProvider = openingMemoryContextProvider ?? memoryContextProvider
        async let memory: String? = Self.withBudget(
            seconds: Self.voiceRagBudgetSeconds, fallback: nil,
            onTimeout: { Self.logger.error("voice memory context missed its budget, call starts without it") }
        ) {
            await memoryProvider?()
        }

        // TODAY's entries come straight from the local DB — NOT RAG. They must always be
        // present and complete: a just-written entry isn't in the semantic index yet, and
        // "what did I write today?" is the most common ask. Fetching them directly also
        // skips the slower semantic path for the entries that matter most.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let todays = entries
            .filter { calendar.isDateInToday($0.createdAt) }
            .sorted { $0.createdAt > $1.createdAt }
        let todayContext = Model1Requests.format(todays, snippetChars: 1000, dateStyle: .dateTimeLocal)
        // RAG retrieves only PAST entries + past chats/calls (today's entries are already
        // included above, so they are never dropped by top-K ranking).
        let todayIds = Set(todays.map(\.id))
        let pastEntries = entries.filter { !todayIds.contains($0.id) }
        let sessions = await Self.withBudget(seconds: Self.voiceRagBudgetSeconds, fallback: []) {
            await self.loadPriorSessions(chats: self.chats, excludingChatId: chatId)
        }
        let recentThreads = Model1Requests.recentThreads(from: entries + Model1Requests.chatSearchEntries(from: sessions, recentUserTurnOnly: true), now: now())
        let searchablePast = pastEntries + Model1Requests.chatSearchEntries(from: sessions)
        let recentText = entries
            .sorted { $0.createdAt > $1.createdAt }
            .prefix(3)
            .map(\.content)
            .joined(separator: "\n\n")
        let ragQuery = String((mirrorFocal ?? focal?.content ?? recentText).suffix(2000))
        let ranked = await Self.withBudget(seconds: Self.voiceRagBudgetSeconds, fallback: []) {
            await Model1Requests.rankedEntries(
                from: searchablePast, query: ragQuery, now: self.now(), searcher: self.coordinator
            )
        }
        // Local timestamp + type per block so the assistant can reason about when/how each
        // entry was made; paired with CURRENT DATE & TIME in the system prompt.
        let ragContext = Model1Requests.format(ranked, snippetChars: 500, dateStyle: .dateTimeLocal)
        let memoryContext = await memory
        return VoiceCallContext(
            name: profile?.displayName ?? "",
            bio: profile?.biography ?? "",
            profile: profile.map { Model1Requests.profileFields(from: $0.details) } ?? [:],
            todayContext: todayContext,
            ragContext: ragContext,
            focalEntry: mirrorFocal ?? focal?.content,
            memoryContext: memoryContext,
            recentThreads: recentThreads
        )
    }

    /// Per-turn retrieval for a local voice call. Semantic search over PAST entries
    /// and past chats/calls (today's are already in the call-start context), formatted
    /// on device from the matched chunks. The whole step, including the local entry
    /// fetch, is bounded to `voiceRagBudgetSeconds`: a slow or cold search costs the
    /// turn its extra context, never its reply.
    func voiceTurnContext(query: String) async -> String {
        guard DevFlags.aiModel1, let journals else { return "" }
        return await Self.withBudget(
            seconds: Self.voiceRagBudgetSeconds, fallback: "",
            onTimeout: { Self.logger.error("voice turn retrieval missed its budget, turn runs without it") }
        ) {
            let entries = (try? await journals.fetchAllEntries()) ?? []
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .current
            let past = entries.filter { !calendar.isDateInToday($0.createdAt) }
            let sessions = await self.loadPriorSessions(chats: self.chats)
            return await Model1Requests.journalContext(
                from: past + Model1Requests.chatSearchEntries(from: sessions), query: query, now: self.now(), searcher: self.coordinator
            )
        }
    }

    /// Races `operation` against a `seconds` deadline, returning `fallback` if the
    /// deadline wins. The loser is never cancelled, just left to finish in the
    /// background and discarded, matching the fail-soft `withBudget` used server-side
    /// (`vapi.ts`) for the equivalent per-turn RAG step.
    private static func withBudget<T: Sendable>(
        seconds: Double,
        fallback: T,
        onTimeout: (@Sendable () -> Void)? = nil,
        operation: @escaping @Sendable () async -> T
    ) async -> T {
        await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            let once = ResumeOnce()
            Task {
                let value = await operation()
                if once.claim() { continuation.resume(returning: value) }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if once.claim() {
                    onTimeout?()
                    continuation.resume(returning: fallback)
                }
            }
        }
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
