import Foundation

/// Errors surfaced by `JournalRepository` implementations.
enum JournalRepositoryError: LocalizedError {
    /// The targeted entry does not exist (e.g. it was deleted while an
    /// update was in flight).
    case entryNotFound(id: String)

    var errorDescription: String? {
        switch self {
        case .entryNotFound(let id):
            return "Journal entry \(id) does not exist."
        }
    }
}

/// Read/write access to the user's journal entries
/// (`journals` top-level collection, filtered by `userId`).
@MainActor
protocol JournalRepository {

    /// Live-updating stream of the most recent entries (newest first).
    /// Emits the current value immediately, then on every change.
    ///
    /// Streams never throw: backend errors are logged and the stream stays
    /// silent until the next good snapshot. Streams capture the user at
    /// creation and must be re-created on auth changes.
    func recentEntries(limit: Int) -> AsyncStream<[JournalEntry]>

    func entriesSince(_ date: Date) async throws -> [JournalEntry]

    /// One page of entries strictly older than `after` (newest first).
    /// Pass nil for the first page.
    func entries(after: Date?, limit: Int) async throws -> [JournalEntry]

    /// Live-updating stream of ALL entries created on the current calendar day
    /// (`createdAt >= startOfDay` in `timezone`), newest first. Feeds the
    /// self-healing "words journaled today" recompute (`TodayWords`) for both the
    /// Home progress ring reconcile.
    ///
    /// The `startOfDay` lower bound is a query optimization only; correctness
    /// across a midnight rollover comes from `TodayWords.total` re-filtering
    /// against the current `now`, so the bound may only ever return a superset of
    /// today. Same stream conventions as `recentEntries` (never throws; emits []
    /// when signed out or the key is unavailable).
    func entriesToday(timezone: TimeZone) -> AsyncStream<[JournalEntry]>

    /// One-shot fetch of ALL of the signed-in user's entries (newest first),
    /// decrypted in-memory. Used by the Insights dashboard for whole-corpus
    /// analysis. Not a listener — a single read. Returns [] when signed out
    /// or the key is unavailable (same convention as `entries(after:)`).
    func fetchAllEntries() async throws -> [JournalEntry]

    /// `fetchAllEntries` plus whether the list is server-confirmed and complete (not
    /// served from the offline cache, no undecodable docs dropped). Whole-corpus sweeps
    /// trust only a confirmed list. Defaults to unconfirmed.
    func fetchAllEntriesWithSource() async throws -> (entries: [JournalEntry], isFromServer: Bool)

    /// One-shot batch read of the signed-in user's entries with these ids,
    /// decrypted in memory. Ids that are missing, deleted, undecodable or owned
    /// by another account are left out. Order is not guaranteed. Used to resolve
    /// search hits without reading the whole library.
    func fetchEntries(ids: [String]) async throws -> [JournalEntry]

    /// Live-updating stream of a single entry; emits nil if it does not exist
    /// or is deleted.
    ///
    /// Streams never throw: backend errors are logged and the stream stays
    /// silent until the next good snapshot. Streams capture the user at
    /// creation and must be re-created on auth changes.
    func entry(id: String) -> AsyncStream<JournalEntry?>

    /// Create or overwrite an entry.
    func save(_ entry: JournalEntry) async throws

    /// Updates ONLY the provided non-nil AI fields on an existing entry.
    /// Throws `JournalRepositoryError.entryNotFound` if the document does
    /// not exist: it must NEVER recreate a deleted entry.
    func updateAIFields(
        id: String,
        title: String?,
        summary: AIGeneration?,
        insights: AIGeneration?,
        prompts: AIPrompts?
    ) async throws

    /// Writes ONLY the cognitive map field on an existing entry. Throws
    /// `JournalRepositoryError.entryNotFound` if the document does not exist: it must
    /// NEVER recreate a deleted entry.
    func updateCognitiveMap(id: String, map: CognitiveMapGeneration) async throws

    func appendPhoto(id: String, item: MediaItem) async throws

    /// Updates an entry's canonical text and appends audio attachments.
    /// Seals `content`, sets `contentEditedAt`, and array-unions
    /// `appendedMedia`. Throws `JournalRepositoryError.entryNotFound` if the
    /// document does not exist — it must NEVER recreate a deleted entry.
    func updateContent(
        id: String,
        content: String,
        wordCount: Int,
        contentEditedAt: Date,
        appendedMedia: [MediaItem]
    ) async throws

    /// Applies a user edit to an entry's title and content, appending an
    /// `EditRecord` to the edit history. `contentEditedAt` is set ONLY when the
    /// content changed (pass nil for a title-only edit, so the summary is not
    /// flagged stale). Throws `JournalRepositoryError.entryNotFound` if the
    /// document does not exist — it must NEVER recreate a deleted entry.
    func applyEntryEdit(
        id: String,
        title: String,
        content: String,
        wordCount: Int,
        contentEditedAt: Date?,
        edit: EditRecord
    ) async throws

    func delete(id: String) async throws

    /// Sets whether this entry is excluded from the shareable daily insights card.
    func setExcludeFromShare(entryId: String, value: Bool) async throws

    /// Count of entries created on the same calendar day as `date` (device
    /// locale), excluding `draftId`. Used to suffix same-day date-titled
    /// entries ("June 26, 2026 2", "June 26, 2026 3", …).
    func countEntries(on date: Date, excluding draftId: String) async throws -> Int
}

extension JournalRepository {
    func entriesSince(_ date: Date) async throws -> [JournalEntry] {
        try await fetchAllEntries().filter { $0.createdAt >= date }
    }

    func appendPhoto(id: String, item: MediaItem) async throws { throw URLError(.unsupportedURL) }

    /// Default: read each id through its single-entry stream. Never reads the
    /// whole library.
    func fetchEntries(ids: [String]) async throws -> [JournalEntry] {
        var found: [JournalEntry] = []
        var seen = Set<String>()
        for id in ids where seen.insert(id).inserted {
            for await entry in entry(id: id) {
                if let entry { found.append(entry) }
                break
            }
        }
        return found
    }

    func fetchAllEntriesWithSource() async throws -> (entries: [JournalEntry], isFromServer: Bool) {
        (try await fetchAllEntries(), false)
    }

    func updateAIFields(
        id: String,
        summary: AIGeneration?,
        insights: AIGeneration?,
        prompts: AIPrompts?
    ) async throws {
        try await updateAIFields(id: id, title: nil, summary: summary, insights: insights, prompts: prompts)
    }
}
