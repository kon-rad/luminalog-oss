import Foundation

/// Plaintext request bodies + context assembly for the server "Model 1"
/// (zero-knowledge) AI path — increment 1c-C of the encryption migration.
///
/// On this path the client decrypts its own context locally (entries, bio,
/// profile, chat history via the existing repositories/`UserKeyStore`) and sends
/// it as PLAINTEXT; the server never touches the DEK. Everything here is used
/// only when `DevFlags.aiModel1` is ON — OFF in production until the 1d cutover,
/// so the legacy ID-based request shape is unchanged today.
///
/// The field names below mirror the server contract EXACTLY:
/// - chat:         server/src/routes/chat.ts       (name, bio, profile, history[], journalContext, focalEntry)
/// - summary:      server/src/routes/ai.ts          (content, type)
/// - entry-map:    server/src/routes/ai.ts          (content, type)
/// - daily-prompt: server/src/routes/ai.ts          (entries[], profile, name)
/// - daily-report: server/src/routes/dailyReport.ts (todayText, relatedContext, sourceEntryIds, name)
/// Do NOT rename a field here without changing the matching server branch.
///
/// This type is a **pure** value: no networking, no Firestore, no crypto, no
/// global state, and it never reads `Date()` internally (callers inject `now`),
/// so it is deterministically unit-testable.
enum Model1Requests {

    // MARK: - Profile fields (server `ProfileFields`)

    /// The onboarding profile as the server's `ProfileFields` object
    /// (services/profileContext.ts). Only non-empty fields are included — the
    /// server treats a missing key the same as an empty value.
    static func profileFields(from details: UserProfile.ProfileDetails) -> [String: String] {
        var out: [String: String] = [:]
        func add(_ key: String, _ value: String?) {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else { return }
            out[key] = trimmed
        }
        add("goals", details.goals)
        add("hobbies", details.hobbies)
        add("age", details.age)
        add("gender", details.gender)
        add("challenges", details.challenges)
        add("dailyHabits", details.dailyHabits)
        add("starSign", details.starSign)
        add("maritalStatus", details.maritalStatus)
        add("location", details.location)
        add("education", details.education)
        add("work", details.work)
        add("favoriteMovies", details.favoriteMovies)
        add("favoriteArtists", details.favoriteArtists)
        add("favoriteBooks", details.favoriteBooks)
        add("languages", details.languages)
        add("friendsDescribe", details.friendsDescribe)
        return out
    }

    // MARK: - Request bodies

    /// Model-1 chat body. Presence of the `history` array is what triggers the
    /// server's Model-1 branch (legacy clients never send one).
    struct ChatBody: Encodable {
        let includePromptDetails = true
        let chatId: String
        let message: String?
        let name: String
        let bio: String
        let profile: [String: String]
        let history: [Turn]
        let journalContext: String
        let focalEntry: String?
        var now: String? = nil
        var todayContext: String? = nil
        var aboutMe: [String]? = nil
        var memoryContext: String? = nil
        var recentThreads: String? = nil
        var opening: Bool? = nil
        var personaId: String?
        var shareMemories: Bool?
        var shareJournal: Bool?
        var shareBiography: Bool?
        var webQuery: String? = nil
        /// Sent only when the user turned on Short replies; the API adds a line to the system prompt.
        var shortReplies: Bool? = nil

        struct Turn: Encodable {
            let role: String
            let content: String
        }
    }

    /// Model-1 summary body. Presence of `content` triggers the server branch.
    struct SummaryBody: Encodable {
        /// Still sent so the legacy server (flag off) can fall back to it.
        let journalId: String
        let content: String
        let type: String
    }

    /// Model-1 full-entry-AI body: PLAINTEXT content + type → summary/insights/prompts.
    struct EntryAIBody: Encodable {
        let content: String
        let type: String
    }

    /// Model-1 cognitive-map body: PLAINTEXT content + type → beats + edges.
    /// Same shape as `EntryAIBody`; kept separate so the two endpoints can diverge
    /// without one silently changing the other's contract.
    struct EntryMapBody: Encodable {
        let content: String
        let type: String
    }

    /// Model-1 daily-prompt body. Presence of `entries` triggers the server branch.
    struct DailyPromptBody: Encodable {
        let name: String
        let profile: [String: String]
        let entries: [Entry]
        var storyType: String? = nil
        var storySet: Bool? = nil

        struct Entry: Encodable {
            let id: String
            let type: String
            let title: String
            let content: String
        }
    }

    /// Model-1 daily-report body. Presence of `todayText` triggers the server branch.
    struct DailyReportBody: Encodable {
        let date: String?
        let force: Bool
        let name: String
        let todayText: String
        let relatedContext: String
        let sourceEntryIds: [String]
    }

    /// Body for `POST /v1/ai/daily-mirror`. Only the inputs the prompt uses
    /// leave the device; the profile and name remain local.
    struct DailyMirrorBody: Encodable {
        let entries: [Entry]
        let previousMirrors: [String]
        let localDate: String

        struct Entry: Encodable {
            let id: String
            let type: String
            let title: String
            let content: String
            let createdAt: String
        }
    }

    // MARK: - Assembly helpers

    /// Prior turns in order. The server appends the current message separately.
    static func historyTurns(from messages: [ChatMessage], excluding messageId: String?) -> [ChatBody.Turn] {
        messages.filter { $0.id != messageId }.map { ChatBody.Turn(role: $0.role.rawValue, content: $0.text) }
    }

    /// Daily-prompt entry projections from the user's most-recent decrypted entries.
    static func promptEntries(
        from entries: [JournalEntry],
        limit: Int = 5,
        snippetChars: Int = 500
    ) -> [DailyPromptBody.Entry] {
        entries.prefix(limit).map { entry in
            DailyPromptBody.Entry(
                id: entry.id,
                type: entry.type.rawValue,
                title: entry.title.isEmpty ? "Untitled" : entry.title,
                content: String(entry.content.prefix(snippetChars))
            )
        }
    }

    /// The entries a Mirror batch is generated from, exactly as sent (excerpt and
    /// all), plus each entry's date so the detail screen can show it.
    static func mirrorSources(
        from entries: [JournalEntry],
        since: Date,
        limit: Int = 20,
        snippetChars: Int = 800
    ) -> [MirrorSource] {
        entries
            .filter { $0.createdAt >= since }
            .prefix(limit)
            .map { entry in
                MirrorSource(
                    id: entry.id,
                    type: entry.type.rawValue,
                    title: entry.title.isEmpty ? "Untitled" : entry.title,
                    createdAt: entry.createdAt,
                    content: String(entry.content.prefix(snippetChars))
                )
            }
    }

    /// The user's entries from the last seven days, newest first, for the morning
    /// encouragement batch. A larger snippet than `promptEntries` because these
    /// messages must be grounded in specifics; `limit` still caps the request size.
    static func encouragementEntries(
        from entries: [JournalEntry],
        since: Date,
        limit: Int = 20,
        snippetChars: Int = 800
    ) -> [DailyMirrorBody.Entry] {
        mirrorSources(from: entries, since: since, limit: limit, snippetChars: snippetChars).map {
            DailyMirrorBody.Entry(
                id: $0.id, type: $0.type, title: $0.title, content: $0.content,
                createdAt: ISO8601DateFormatter().string(from: $0.createdAt)
            )
        }
    }

    /// Client-side RAG context string, mirroring the server retriever's format
    /// (journalRetriever.ts): `[#i — type · title · date]\n<snippet>` blocks
    /// joined by a blank line. Ranks with `EntryRetriever` (keyword + recency).
    ///
    /// This is the pure keyword path — kept as the fallback for the semantic
    /// overload below (and covered by its own tests). It is byte-identical to the
    /// pre-1c-D behavior.
    static func journalContext(
        from entries: [JournalEntry],
        query: String,
        now: Date,
        topK: Int = 5,
        snippetChars: Int = 500,
        retriever: EntryRetriever = EntryRetriever()
    ) -> String {
        let top = retriever.topK(topK, matching: query, in: entries, now: now)
        return format(top, snippetChars: snippetChars)
    }

    /// Spoken or typed follow-ups such as “what did I name it?” can inherit their
    /// subject from the preceding assistant turns. Keep the current words intact.
    static func conversationQuery(message: String?, history: [ChatMessage], openingContext: String = "") -> String {
        guard let message else { return String(openingContext.suffix(2000)) }
        let previous = history.filter { $0.role == .assistant }.suffix(2).map(\.text)
        return String((previous + [message]).joined(separator: " ").suffix(2000))
    }

    /// Semantic-first RAG context string (increment 1c-D / 19b). When `searcher`
    /// is non-nil it embeds `query`, takes the top-`topK` entry ids by cosine
    /// similarity, and formats the matching entries in that ranked order. Falls
    /// back to the pure keyword `journalContext` above whenever the semantic path
    /// yields nothing usable — an empty index, a thrown error, or ids that don't
    /// resolve to any of the supplied `entries` — so it is a HYBRID that is never
    /// worse than today. Passing `searcher: nil` is exactly the keyword path.
    ///
    /// Callers only reach this with a non-nil `searcher` when `DevFlags.aiModel1`
    /// is ON; with the flag OFF the legacy sync keyword path runs unchanged.
    static func journalContext(
        from entries: [JournalEntry],
        query: String,
        now: Date,
        topK: Int = 5,
        snippetChars: Int = 500,
        retriever: EntryRetriever = EntryRetriever(),
        searcher: SemanticIndexCoordinating?
    ) async -> String {
        // Server-RAG chunk-only context: the searcher returns chunk references and
        // we format ONLY those matched chunks (re-extracted on-device via the
        // deterministic `JournalChunker`), not whole entries. Falls through to the
        // entry-level ranking on any miss (empty index, error), so it is never worse.
        if let searcher,
           let refs = try? await searcher.searchChunks(query: query, k: topK), !refs.isEmpty {
            let ctx = chunkContext(from: entries, refs: refs, snippetChars: snippetChars)
            if !ctx.isEmpty { return ctx }
        }
        let ranked = await rankedEntries(
            from: entries, query: query, now: now, topK: topK, retriever: retriever, searcher: searcher
        )
        return format(ranked, snippetChars: snippetChars)
    }

    /// Chunk-only RAG context (Architecture A): for each chunk ref, re-run the
    /// deterministic `JournalChunker` on the resolved entry and format
    /// `chunk[chunkIndex]` with a timestamp, entry type and excerpt label.
    /// Refs that don't resolve (unknown entry id / out-of-range chunk) are skipped.
    /// Pure + testable; only the server-RAG path uses it.
    static func chunkContext(
        from entries: [JournalEntry],
        refs: [ChunkRef],
        snippetChars: Int = 600
    ) -> String {
        let byId = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let blocks = refs.compactMap { ref -> (entry: JournalEntry, text: String)? in
            guard let entry = byId[ref.entryId] else { return nil }
            let chunks = JournalChunker.chunks(of: entry.content)
            guard ref.chunkIndex >= 0, ref.chunkIndex < chunks.count else { return nil }
            return (entry, String(chunks[ref.chunkIndex].prefix(snippetChars)))
        }
        return conversationRecords(blocks, full: false)
    }

    static func fullJournalContext(from entries: [JournalEntry]) -> String {
        conversationRecords(entries.map { (entry: $0, text: $0.content) }, full: true)
    }

    private static func conversationRecords(
        _ blocks: [(entry: JournalEntry, text: String)], full: Bool
    ) -> String {
        let formatter = dateTimeFormatter(.current)
        let heading = full ? "FULL JOURNAL ENTRIES:" : "JOURNAL ENTRY EXCERPTS:"
        let records = blocks.enumerated().map { index, block in
            let entry = block.entry
            let title = entry.title.isEmpty ? "Untitled" : entry.title
            let stamp = formatter.string(from: entry.createdAt)
            let isChat = IndexingChatRepository.chatId(from: entry.id) != nil
            let source = full ? "full journal entry" : (isChat ? "conversation excerpt" : "excerpt")
            return "[#\(index + 1) — \(typeLabel(entry.type)) · \(title) · \(stamp) · \(source)]\n\(block.text)"
        }.joined(separator: "\n\n")
        return records.isEmpty ? "" : "\(heading)\n\(records)"
    }

    /// The semantic-first ranked entries (with the keyword+recency hybrid fallback)
    /// that back `journalContext`. Exposed so callers can post-process the ranked set
    /// before formatting — e.g. the voice path unions today's entries in so the
    /// assistant never misses an entry the user just wrote.
    static func rankedEntries(
        from entries: [JournalEntry],
        query: String,
        now: Date,
        topK: Int = 5,
        retriever: EntryRetriever = EntryRetriever(),
        searcher: SemanticIndexCoordinating?
    ) async -> [JournalEntry] {
        if let searcher,
           let ids = try? await searcher.search(query: query, k: topK), !ids.isEmpty {
            let byId = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let ranked = ids.compactMap { byId[$0] }
            if !ranked.isEmpty { return ranked }
        }
        // Hybrid fallback: identical to the legacy keyword path.
        return retriever.topK(topK, matching: query, in: entries, now: now)
    }

    /// How per-entry timestamps and types are rendered in the RAG context.
    enum ContextDateStyle {
        /// `yyyy-MM-dd` in UTC with the raw type value — the server-mirrored shape
        /// used by the text-chat path (byte-identical to the pre-1c-D behavior).
        case dayUTC
        /// `yyyy-MM-dd HH:mm` in `timeZone` (device-local) with a human type label —
        /// used by the voice path so the assistant can reason about *when* and *how*
        /// each entry was made ("today's voice note", "yesterday's handwritten page").
        case dateTimeLocal
    }

    /// Format ranked entries into the RAG block string. Shared by the keyword and
    /// semantic paths; `dateStyle` selects the legacy server shape (text) or the
    /// timestamped local shape (voice).
    static func format(
        _ entries: [JournalEntry],
        snippetChars: Int,
        dateStyle: ContextDateStyle = .dayUTC,
        timeZone: TimeZone = .current
    ) -> String {
        let localFormatter = dateStyle == .dateTimeLocal ? dateTimeFormatter(timeZone) : nil
        let heading = "JOURNAL ENTRY EXCERPTS:"
        let records = entries.enumerated().map { index, entry in
            let title = entry.title.isEmpty ? "Untitled" : entry.title
            let snippet = String(entry.content.prefix(snippetChars))
            switch dateStyle {
            case .dayUTC:
                let date = dayFormatter.string(from: entry.createdAt)
                return "[#\(index + 1) — \(entry.type.rawValue) · \(title) · \(date) · excerpt]\n\(snippet)"
            case .dateTimeLocal:
                let stamp = localFormatter!.string(from: entry.createdAt)
                return "[#\(index + 1) — \(typeLabel(entry.type)) · \(title) · \(stamp) · excerpt]\n\(snippet)"
            }
        }.joined(separator: "\n\n")
        return records.isEmpty ? "" : "\(heading)\n\(records)"
    }

    /// Human, voice-friendly label for an entry type. `image` entries are the user's
    /// handwritten journal pages, so we name them as such for the assistant.
    static func typeLabel(_ type: JournalType) -> String {
        switch type {
        case .text:  return "text"
        case .voice: return "voice"
        case .video: return "video"
        case .image, .hand: return "handwritten image"
        }
    }

    /// `yyyy-MM-dd HH:mm` in `timeZone` — the device-local stamp for the voice path.
    static func dateTimeFormatter(_ timeZone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }

    /// Compact summary of recent open threads and emotional momentum from the last
    /// `days` days (cognitive-map spine/intent/feeling beats, falling back to entry
    /// summaries or titles). Used to make both text chats and voice calls engaging
    /// from the first question.
    static func recentThreads(
        from entries: [JournalEntry],
        now: Date,
        days: Int = 7,
        limit: Int = 5,
        maxChars: Int = 1_000,
        timeZone: TimeZone = .current
    ) -> String? {
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        let recent = entries
            .filter { $0.createdAt >= cutoff }
            .sorted { $0.createdAt > $1.createdAt }
            .prefix(limit)
        guard !recent.isEmpty else { return nil }

        let dateFmt = DateFormatter()
        dateFmt.locale = Locale(identifier: "en_US_POSIX")
        dateFmt.timeZone = timeZone
        dateFmt.dateFormat = "yyyy-MM-dd"

        var lines: [String] = []
        var totalChars = 0
        for entry in recent {
            let dateStr = dateFmt.string(from: entry.createdAt)
            let title = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = title.isEmpty ? "Untitled" : title

            let snippet: String
            if let beats = entry.cognitiveMap?.map.drawnBeats, !beats.isEmpty {
                let prioritized = beats.sorted { a, b in
                    func priority(_ beat: Beat) -> Int {
                        if beat.isSpine { return 0 }
                        if beat.kind == .intent { return 1 }
                        if beat.kind == .feeling { return 2 }
                        return 3
                    }
                    return priority(a) < priority(b)
                }
                snippet = prioritized.prefix(3).map(\.text).joined(separator: "; ")
            } else if let summary = entry.summary?.text.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
                snippet = summary
            } else {
                let trimmed = entry.content.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                snippet = String(trimmed.prefix(120))
            }

            let line = "- \(dateStr) (\(label)): \(snippet)"
            if totalChars + line.count + 1 > maxChars, !lines.isEmpty { break }
            lines.append(line)
            totalChars += line.count + 1
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// Projects decrypted chats and voice calls into searchable `JournalEntry`
    /// records keyed by `"chat:<id>"` so semantic chunk retrieval resolves past
    /// conversations alongside journal entries without duplicating RAG code.
    static func chatSearchEntries(
        from chats: [(Chat, [ChatMessage])],
        excludingChatId: String? = nil,
        recentUserTurnOnly: Bool = false
    ) -> [JournalEntry] {
        chats.compactMap { chat, messages in
            if let excludingChatId, chat.id == excludingChatId { return nil }
            let userTurns = messages.filter {
                $0.role == .user && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            guard let latest = userTurns.max(by: { $0.createdAt < $1.createdAt }) else { return nil }
            let formatted = recentUserTurnOnly ? latest.text : IndexingChatRepository.formatForIndexing(messages)
            guard !formatted.isEmpty else { return nil }
            let defaultTitle = chat.kind == .voice ? "Voice call" : "Text chat"
            let title = chat.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? defaultTitle : chat.title
            return JournalEntry(
                id: IndexingChatRepository.vectorId(for: chat.id),
                userId: chat.userId,
                type: chat.kind == .voice ? .voice : .text,
                title: title,
                createdAt: recentUserTurnOnly ? latest.createdAt : chat.createdAt,
                content: formatted,
                wordCount: WordCount.of(formatted)
            )
        }
    }

    /// `yyyy-MM-dd` in UTC — matches the server's `indexedAt.slice(0, 10)` shape.
    static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()
}
