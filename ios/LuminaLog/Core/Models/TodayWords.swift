import Foundation

/// The single source of truth for "how many words were journaled today".
///
/// Sums `WordCount.of(content)` over every entry whose `createdAt` falls on the
/// same calendar day as `now` in the user's `timezone`. It is a pure recompute —
/// no deltas, no accumulators — so it is idempotent and self-healing: a failed
/// transcription that is retried later, an edit, or a delete all just change the
/// underlying entries, and the total re-derives correctly.
///
/// The day boundary lives here (midnight in `timezone`, evaluated against the
/// current `now`). Because the filter re-evaluates against `now`, the total stays
/// correct across a midnight rollover even if the entry list was fetched the
/// previous day — any date-bounded query feeding this is only an optimization,
/// never the correctness boundary.
enum TodayWords {
    static func total(from entries: [JournalEntry], timezone: TimeZone, now: Date = Date()) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timezone
        return entries
            .filter { calendar.isDate($0.createdAt, inSameDayAs: now) }
            .reduce(0) { $0 + WordCount.of($1.content) }
    }

    /// User-authored words spoken or typed in text chats and voice calls today.
    /// Assistant replies are intentionally excluded so only the user's own words
    /// count toward the daily goal.
    static func chatUserWords(from messages: [ChatMessage], timezone: TimeZone, now: Date = Date()) -> Int {
        userMessages(from: messages, timezone: timezone, now: now)
            .reduce(0) { $0 + WordCount.of($1.text) }
    }

    static func userMessages(from messages: [ChatMessage], timezone: TimeZone, now: Date) -> [ChatMessage] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timezone
        return messages
            .filter { $0.role == .user && calendar.isDate($0.createdAt, inSameDayAs: now) }
    }

    /// Combined daily word total across today's journal entries and today's
    /// user-authored chat and voice call messages.
    static func total(
        from entries: [JournalEntry],
        chatMessages: [ChatMessage],
        timezone: TimeZone,
        now: Date = Date()
    ) -> Int {
        total(from: entries, timezone: timezone, now: now)
            + chatUserWords(from: chatMessages, timezone: timezone, now: now)
    }

    /// Fetches all messages from chats that had activity today (in `timezone`).
    @MainActor
    static func loadTodaysChatMessages(
        from chats: [Chat],
        repository: ChatRepository,
        timezone: TimeZone,
        now: Date = Date()
    ) async -> [ChatMessage] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timezone
        let startOfDay = calendar.startOfDay(for: now)
        let activeToday = chats.filter {
            $0.lastMessageAt >= startOfDay || $0.createdAt >= startOfDay
        }
        var collected: [ChatMessage] = []
        for chat in activeToday {
            if Task.isCancelled { return collected }
            let msgs = (try? await repository.fetchMessages(chatId: chat.id)) ?? []
            collected.append(contentsOf: msgs)
        }
        return collected
    }
}
