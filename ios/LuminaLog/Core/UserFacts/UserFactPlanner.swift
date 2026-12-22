import Foundation

/// A single source episode eligible for memory extraction: journal entry, voice call,
/// text chat session, or Life Story interview sitting.
struct MemoryEpisode: Equatable, Sendable {
    let ref: EvidenceRef
    /// Canonical episode timestamp (entry `createdAt` or chat `createdAt`).
    let date: Date
    /// Watermark stamp in whole milliseconds; re-queues when it changes.
    let stamp: Int64
    let title: String
    let text: String
    let beats: [EpisodeBeatHintInput]

    var id: String { ref.encoded }
    var sourceKind: MemorySourceKind { ref.kind }

    var maxChars: Int {
        sourceKind == .lifeStory ? UserFactPlanner.lifeStoryMaxChars : UserFactPlanner.entryMaxChars
    }
}

/// Pure: decides which episodes to read next and builds the request. Chronological
/// (oldest first) on purpose: invalidating a fact only makes sense in time order.
/// Spec: docs/superpowers/specs/2026-12-02-memory-facts-v2-crosslink-design.md.
enum UserFactPlanner {

    static let promptVersion = 3
    /// State saved before this version may hold entries skipped by an outage; released once.
    static let skipRetryVersion = 3
    static let maxEntriesPerBatch = 8
    static let maxBatchChars = 16_000
    static let entryMaxChars = 3_000
    static let lifeStoryMaxChars = 6_000
    /// Lets a voice memo finish transcribing and quick edits land before passive sweeps.
    static let settleInterval: TimeInterval = 30 * 60
    /// Voice call / Life Story sitting inactivity threshold when `endedReason` is absent.
    static let callSettleInterval: TimeInterval = 2 * 60
    /// Text chat inactivity threshold for passive sweeps.
    static let textChatSettleInterval: TimeInterval = 15 * 60
    /// Substantive single-turn text chat character threshold.
    static let substantiveUserTurnMinChars = 40
    static let maxKnownFacts = 150
    static let maxRejected = 50
    static let soloAfterFailures = 2
    static let skipAfterFailures = 4

    struct Batch: Equatable, Sendable {
        let request: UserFactsRequest
        /// Episode id to the stamp recorded once the batch is applied.
        let stamps: [String: Int64]
        /// Ref (`f1`...) to fact id.
        let refs: [String: String]
        /// Episode id to its canonical date. The only source of dates for facts.
        let entryDates: [String: Date]
        /// Episode id -> (beatId -> beatText) for resolving `op.beatIds` into `FactBeatLink`s.
        let beatTextsByEpisode: [String: [String: String]]

        var entryIds: [String] { request.entries.map(\.id) }
    }

    // MARK: - Stamps and Eligibility

    /// `contentEditedAt ?? createdAt` in whole milliseconds. A new stamp re-queues an entry.
    static func stamp(_ entry: JournalEntry) -> Int64 {
        wholeMillis(entry.contentEditedAt ?? entry.createdAt)
    }

    static func stamp(_ chat: Chat) -> Int64 {
        wholeMillis(chat.lastMessageAt)
    }

    private static func wholeMillis(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded(.down))
    }

    static func isEligible(_ entry: JournalEntry, now: Date, requireSettled: Bool = true) -> Bool {
        guard !entry.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if let status = entry.processingStatus, status != .ready { return false }
        if entry.transcriptStatus == .processing { return false }
        if !requireSettled { return true }
        return now.timeIntervalSince(entry.contentEditedAt ?? entry.createdAt) >= settleInterval
    }

    static func episode(from entry: JournalEntry, now: Date = Date(), requireSettled: Bool = false) -> MemoryEpisode? {
        guard isEligible(entry, now: now, requireSettled: requireSettled) else { return nil }
        let beats = (entry.cognitiveMap?.map.drawnBeats ?? []).map {
            EpisodeBeatHintInput(id: $0.id, text: $0.text, kind: $0.kind.rawValue)
        }
        return MemoryEpisode(
            ref: EvidenceRef(kind: .journal, id: entry.id),
            date: entry.createdAt,
            stamp: stamp(entry),
            title: entry.title,
            text: String(entry.content.prefix(entryMaxChars)),
            beats: beats
        )
    }

    static func episode(
        from chat: Chat,
        messages: [ChatMessage],
        now: Date = Date(),
        requireSettled: Bool = true
    ) -> MemoryEpisode? {
        guard !chat.isTemporary, chat.personaId == nil || chat.companionSharing != nil else { return nil }
        // Only the user's own words provide evidence, never a character's fictional backstory.
        let evidence = chat.personaId == nil ? messages : messages.filter { $0.role == .user }
        let sortedMessages = evidence.sorted { $0.createdAt < $1.createdAt }
        let userTurns = sortedMessages.filter {
            $0.role == .user && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        switch chat.kind {
        case .voice:
            let isLifeStory = chat.interviewId != nil
            if requireSettled {
                let ended = chat.endedReason != nil
                let inactive = now.timeIntervalSince(chat.lastMessageAt) >= callSettleInterval
                guard ended || inactive else { return nil }
            }
            let maxChars = isLifeStory ? lifeStoryMaxChars : entryMaxChars
            let formatted: String
            if !userTurns.isEmpty {
                formatted = formatConversation(sortedMessages, maxChars: maxChars, takeTail: false)
            } else if chat.personaId == nil, let raw = chat.rawTranscript?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                formatted = String(raw.prefix(maxChars))
            } else {
                return nil
            }
            guard !formatted.isEmpty else { return nil }
            let kind: MemorySourceKind = isLifeStory ? .lifeStory : .voiceCall
            let title: String
            if isLifeStory {
                if let section = chat.interviewSection, !section.isEmpty {
                    title = "Life story \u{00B7} Part \(section)"
                } else {
                    title = chat.title.isEmpty ? "Life story" : chat.title
                }
            } else {
                title = chat.title.isEmpty ? "Voice call" : chat.title
            }
            return MemoryEpisode(
                ref: EvidenceRef(kind: kind, id: chat.id),
                date: chat.createdAt,
                stamp: stamp(chat),
                title: title,
                text: formatted,
                beats: []
            )

        case .text:
            let hasEnoughUserTurns = userTurns.count >= 2
                || userTurns.contains { $0.text.trimmingCharacters(in: .whitespacesAndNewlines).count > substantiveUserTurnMinChars }
            guard hasEnoughUserTurns else { return nil }
            if requireSettled {
                guard now.timeIntervalSince(chat.lastMessageAt) >= textChatSettleInterval else { return nil }
            }
            let formatted = formatConversation(sortedMessages, maxChars: entryMaxChars, takeTail: true)
            guard !formatted.isEmpty else { return nil }
            return MemoryEpisode(
                ref: EvidenceRef(kind: .textChat, id: chat.id),
                date: chat.createdAt,
                stamp: stamp(chat),
                title: chat.title.isEmpty ? "Text chat" : chat.title,
                text: formatted,
                beats: []
            )
        }
    }

    static func formatConversation(_ messages: [ChatMessage], maxChars: Int, takeTail: Bool) -> String {
        let lines = messages.compactMap { msg -> String? in
            let body = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { return nil }
            let speaker = msg.role == .user ? "[User]" : "[Argo]"
            return "\(speaker): \(body)"
        }
        let joined = lines.joined(separator: "\n")
        guard joined.count > maxChars else { return joined }
        if takeTail {
            return String(joined.suffix(maxChars))
        }
        return String(joined.prefix(maxChars))
    }

    // MARK: - Pending & Batching

    /// Looks up a watermark stamp, falling back to bare v1 journal entry IDs so
    /// already-processed v1 journal entries are not needlessly re-extracted.
    static func storedStamp(for ref: EvidenceRef, in map: [String: Int64]) -> Int64? {
        if let exact = map[ref.encoded] { return exact }
        if ref.kind == .journal, let legacy = map[ref.id] { return legacy }
        return nil
    }

    static func failureCount(for ref: EvidenceRef, in map: [String: Int]) -> Int {
        map[ref.encoded] ?? (ref.kind == .journal ? (map[ref.id] ?? 0) : 0)
    }

    /// Eligible entries not yet read (or skipped) at their current stamp, oldest first.
    static func pending(entries: [JournalEntry], state: UserFactExtractionState, now: Date) -> [JournalEntry] {
        entries
            .filter { isEligible($0, now: now, requireSettled: true) }
            .filter { entry in
                let ref = EvidenceRef(kind: .journal, id: entry.id)
                let s = stamp(entry)
                return storedStamp(for: ref, in: state.processed) != s
                    && storedStamp(for: ref, in: state.skipped) != s
            }
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    static func pending(episodes: [MemoryEpisode], state: UserFactExtractionState) -> [MemoryEpisode] {
        episodes
            .filter { ep in
                storedStamp(for: ep.ref, in: state.processed) != ep.stamp
                    && storedStamp(for: ep.ref, in: state.skipped) != ep.stamp
            }
            .sorted { ($0.date, $0.id) < ($1.date, $1.id) }
    }

    /// Convenience wrapper for journal-only callers and existing tests.
    static func nextBatch(
        entries: [JournalEntry],
        facts: [UserFact],
        state: UserFactExtractionState,
        now: Date,
        timeZone: TimeZone
    ) -> Batch? {
        let episodes = entries.compactMap { episode(from: $0, now: now, requireSettled: true) }
        return nextBatch(episodes: episodes, facts: facts, state: state, now: now, timeZone: timeZone)
    }

    static func nextBatch(
        episodes: [MemoryEpisode],
        facts: [UserFact],
        state: UserFactExtractionState,
        now: Date,
        timeZone: TimeZone
    ) -> Batch? {
        let queue = pending(episodes: episodes, state: state)
        guard let first = queue.first else { return nil }

        func needsSolo(_ ep: MemoryEpisode) -> Bool {
            failureCount(for: ep.ref, in: state.failures) >= soloAfterFailures
        }

        var chosen = [first]
        if !needsSolo(first) {
            var chars = min(first.text.count, first.maxChars)
            for ep in queue.dropFirst() {
                guard chosen.count < maxEntriesPerBatch, !needsSolo(ep) else { break }
                let size = min(ep.text.count, ep.maxChars)
                guard chars + size <= maxBatchChars else { break }
                chars += size
                chosen.append(ep)
            }
        }
        return buildBatch(chosen: chosen, facts: facts, now: now, timeZone: timeZone)
    }

    /// Builds an immediate single-episode batch (used on journal finalize, call end, chat settle).
    static func singleEpisodeBatch(
        episode: MemoryEpisode,
        facts: [UserFact],
        now: Date,
        timeZone: TimeZone
    ) -> Batch {
        buildBatch(chosen: [episode], facts: facts, now: now, timeZone: timeZone)
    }

    private static func buildBatch(
        chosen: [MemoryEpisode],
        facts: [UserFact],
        now: Date,
        timeZone: TimeZone
    ) -> Batch {
        let day = DateFormatter()
        day.calendar = Calendar(identifier: .gregorian)
        day.locale = Locale(identifier: "en_US_POSIX")
        day.timeZone = timeZone
        day.dateFormat = "yyyy-MM-dd"

        let entryInputs = chosen.map { ep in
            UserFactsEntryInput(
                id: ep.id,
                sourceKind: ep.sourceKind.rawValue,
                date: day.string(from: ep.date),
                title: ep.title,
                text: String(ep.text.prefix(ep.maxChars)),
                beats: ep.beats.isEmpty ? nil : ep.beats
            )
        }

        let known = facts
            .filter { $0.status == .active }
            .sorted { a, b in
                let ai = a.effectiveImportance(now: now)
                let bi = b.effectiveImportance(now: now)
                if ai != bi { return ai > bi }
                return a.lastConfirmedAt > b.lastConfirmedAt
            }
            .prefix(maxKnownFacts)
        var refs: [String: String] = [:]
        var knownInputs: [KnownFactInput] = []
        for (index, fact) in known.enumerated() {
            let ref = "f\(index + 1)"
            refs[ref] = fact.id
            knownInputs.append(KnownFactInput(
                ref: ref, category: fact.category.rawValue, subject: fact.subject, statement: fact.statement,
                since: fact.validFrom.map { day.string(from: $0) }, userAuthored: fact.userAuthored
            ))
        }

        let rejected = facts
            .filter { $0.status == .rejected }
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(maxRejected)
            .map { RejectedFactInput(category: $0.category.rawValue, statement: $0.statement) }

        var beatTextsByEpisode: [String: [String: String]] = [:]
        for ep in chosen where !ep.beats.isEmpty {
            beatTextsByEpisode[ep.id] = Dictionary(uniqueKeysWithValues: ep.beats.map { ($0.id, $0.text) })
        }

        return Batch(
            request: UserFactsRequest(entries: entryInputs, facts: knownInputs, rejected: Array(rejected)),
            stamps: Dictionary(uniqueKeysWithValues: chosen.map { ($0.id, $0.stamp) }),
            refs: refs,
            entryDates: Dictionary(uniqueKeysWithValues: chosen.map { ($0.id, $0.date) }),
            beatTextsByEpisode: beatTextsByEpisode
        )
    }
}
