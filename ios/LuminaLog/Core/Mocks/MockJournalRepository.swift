import Foundation

/// In-memory `JournalRepository` for demo mode and tests.
/// Streams re-emit whenever the backing store changes.
@MainActor
final class MockJournalRepository: JournalRepository {

    private var store: [JournalEntry]

    /// Test hook: when > 0, `updateAIFields` suspends this long before writing, so
    /// a stalled persist (Firestore server-ack that never lands) can be simulated.
    var updateAIFieldsDelayNanos: UInt64 = 0

    private var listContinuations: [UUID: (limit: Int, continuation: AsyncStream<[JournalEntry]>.Continuation)] = [:]
    private var todayContinuations: [UUID: (timezone: TimeZone, continuation: AsyncStream<[JournalEntry]>.Continuation)] = [:]
    private var entryContinuations: [UUID: (id: String, continuation: AsyncStream<JournalEntry?>.Continuation)] = [:]

    init(entries: [JournalEntry] = MockData.journalEntries) {
        store = entries.sorted { $0.createdAt > $1.createdAt }
    }

    // MARK: - JournalRepository

    func recentEntries(limit: Int) -> AsyncStream<[JournalEntry]> {
        AsyncStream { continuation in
            let key = UUID()
            listContinuations[key] = (limit, continuation)
            continuation.onTermination = { [weak self] _ in
                // onTermination runs off the main actor; hop back before
                // touching main-actor state.
                Task { @MainActor in
                    self?.listContinuations[key] = nil
                }
            }
            continuation.yield(Array(store.prefix(limit)))
        }
    }

    func entriesToday(timezone: TimeZone) -> AsyncStream<[JournalEntry]> {
        AsyncStream { continuation in
            let key = UUID()
            todayContinuations[key] = (timezone, continuation)
            continuation.onTermination = { [weak self] _ in
                // onTermination runs off the main actor; hop back before
                // touching main-actor state.
                Task { @MainActor in
                    self?.todayContinuations[key] = nil
                }
            }
            continuation.yield(entriesOnCurrentDay(timezone: timezone))
        }
    }

    private func entriesOnCurrentDay(timezone: TimeZone) -> [JournalEntry] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timezone
        let now = Date()
        return store.filter { calendar.isDate($0.createdAt, inSameDayAs: now) }
    }

    func entries(after: Date?, limit: Int) async throws -> [JournalEntry] {
        let page = store
            .filter { entry in
                guard let after else { return true }
                return entry.createdAt < after
            }
            .prefix(limit)
        return Array(page)
    }

    func fetchEntries(ids: [String]) async throws -> [JournalEntry] {
        let wanted = Set(ids)
        return store.filter { wanted.contains($0.id) }
    }

    func fetchAllEntries() async throws -> [JournalEntry] {
        // `store` is kept sorted newest-first.
        store
    }

    /// The in-memory store is the source of truth, so its reads count as confirmed.
    func fetchAllEntriesWithSource() async throws -> (entries: [JournalEntry], isFromServer: Bool) {
        (store, true)
    }

    func entry(id: String) -> AsyncStream<JournalEntry?> {
        AsyncStream { continuation in
            let key = UUID()
            entryContinuations[key] = (id, continuation)
            continuation.onTermination = { [weak self] _ in
                // onTermination runs off the main actor; hop back before
                // touching main-actor state.
                Task { @MainActor in
                    self?.entryContinuations[key] = nil
                }
            }
            continuation.yield(store.first { $0.id == id })
        }
    }

    func save(_ entry: JournalEntry) async throws {
        if let index = store.firstIndex(where: { $0.id == entry.id }) {
            // Mirror production `setData(merge: true)` + `firestoreData` omitting
            // nil AI fields: a save that carries no AI (the background pipeline's
            // status writes) must NOT clear summary/insights/prompts an earlier
            // `updateAIFields` persisted. Preserve them when the incoming entry
            // leaves them nil.
            var merged = entry
            merged.summary = merged.summary ?? store[index].summary
            merged.insights = merged.insights ?? store[index].insights
            merged.prompts = merged.prompts ?? store[index].prompts
            store[index] = merged
        } else {
            store.append(entry)
        }
        store.sort { $0.createdAt > $1.createdAt }
        broadcast(changedId: entry.id)
    }

    func updateAIFields(
        id: String,
        title: String?,
        summary: AIGeneration?,
        insights: AIGeneration?,
        prompts: AIPrompts?
    ) async throws {
        if updateAIFieldsDelayNanos > 0 {
            try await Task.sleep(nanoseconds: updateAIFieldsDelayNanos)
        }
        guard let index = store.firstIndex(where: { $0.id == id }) else {
            throw JournalRepositoryError.entryNotFound(id: id)
        }
        if let title, !title.isEmpty { store[index].title = title }
        if let summary { store[index].summary = summary }
        if let insights { store[index].insights = insights }
        if let prompts { store[index].prompts = prompts }
        broadcast(changedId: id)
    }

    /// Cognitive maps written through this mock, keyed by entry id, so a test can
    /// assert that generation actually persisted rather than merely ran.
    private(set) var updatedMaps: [String: CognitiveMapGeneration] = [:]

    func updateCognitiveMap(id: String, map: CognitiveMapGeneration) async throws {
        guard let index = store.firstIndex(where: { $0.id == id }) else {
            throw JournalRepositoryError.entryNotFound(id: id)
        }
        updatedMaps[id] = map
        store[index].cognitiveMap = map
        broadcast(changedId: id)
    }

    func appendPhoto(id: String, item: MediaItem) async throws {
        guard let index = store.firstIndex(where: { $0.id == id }) else {
            throw JournalRepositoryError.entryNotFound(id: id)
        }
        store[index].media.append(item)
        broadcast(changedId: id)
    }

    func updateContent(
        id: String,
        content: String,
        wordCount: Int,
        contentEditedAt: Date,
        appendedMedia: [MediaItem]
    ) async throws {
        guard let index = store.firstIndex(where: { $0.id == id }) else {
            throw JournalRepositoryError.entryNotFound(id: id)
        }
        store[index].content = content
        store[index].wordCount = wordCount
        store[index].contentEditedAt = contentEditedAt
        store[index].media.append(contentsOf: appendedMedia)
        broadcast(changedId: id)
    }

    func applyEntryEdit(
        id: String,
        title: String,
        content: String,
        wordCount: Int,
        contentEditedAt: Date?,
        edit: EditRecord
    ) async throws {
        guard let index = store.firstIndex(where: { $0.id == id }) else {
            throw JournalRepositoryError.entryNotFound(id: id)
        }
        store[index].title = title
        store[index].content = content
        store[index].wordCount = wordCount
        if let contentEditedAt { store[index].contentEditedAt = contentEditedAt }
        store[index].editHistory.append(edit)
        broadcast(changedId: id)
    }

    func delete(id: String) async throws {
        store.removeAll { $0.id == id }
        broadcast(changedId: id)
    }

    func setExcludeFromShare(entryId: String, value: Bool) async throws {
        guard let index = store.firstIndex(where: { $0.id == entryId }) else { return }
        store[index].excludeFromShare = value
        broadcast(changedId: entryId)
    }

    func countEntries(on date: Date, excluding draftId: String) async throws -> Int {
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: date)
        guard let end = calendar.date(byAdding: .day, value: 1, to: start) else { return 0 }
        return store.filter { entry in
            entry.id != draftId && entry.createdAt >= start && entry.createdAt < end
        }.count
    }

    // MARK: - Broadcast

    private func broadcast(changedId: String) {
        for (_, value) in listContinuations {
            value.continuation.yield(Array(store.prefix(value.limit)))
        }
        for (_, value) in todayContinuations {
            value.continuation.yield(entriesOnCurrentDay(timezone: value.timezone))
        }
        for (_, value) in entryContinuations where value.id == changedId {
            value.continuation.yield(store.first { $0.id == changedId })
        }
    }
}
