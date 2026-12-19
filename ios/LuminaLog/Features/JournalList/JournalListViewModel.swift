import Foundation
import OSLog

/// Drives the Journal list (design §3): pagination, live updates of the
/// newest page, client-side type filtering, and date grouping.
@MainActor
final class JournalListViewModel: ObservableObject {

    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "journal-list")

    // MARK: - Filter

    /// Type filter chips: All / Text / Voice / Video / Image / Prompted.
    enum TypeFilter: Hashable {
        case all
        case type(JournalType)
        case withPrompt

        static let allFilters: [TypeFilter] = [.all] + JournalType.allCases.map { .type($0) } + [.withPrompt]

        var title: String {
            switch self {
            case .all: return "All"
            case .type(let type): return type.displayName
            case .withPrompt: return "Prompted"
            }
        }
    }

    // MARK: - Sections

    /// A date-grouped section of the displayed entries.
    struct EntrySection: Identifiable, Equatable {
        let title: String
        let entries: [JournalEntry]
        var id: String { title }
    }

    // MARK: - Published state

    /// All loaded entries, newest first (paginated + live-merged).
    @Published private(set) var entries: [JournalEntry] = []
    @Published private(set) var isLoadingFirstPage = true
    @Published private(set) var isLoadingFilter = false
    @Published private(set) var isLoadingNextPage = false
    /// True when the first page failed to load — the view shows an error
    /// state with Retry instead of "No entries yet".
    @Published private(set) var loadFailed = false
    @Published var filter: TypeFilter = .all

    /// False once a page comes back shorter than `pageSize`.
    private(set) var hasMorePages = true

    private let journals: JournalRepository
    private let pageSize: Int
    private var liveTask: Task<Void, Never>?
    private var hasStarted = false
    private var fetchGeneration = 0

    init(journals: JournalRepository, pageSize: Int = 20) {
        self.journals = journals
        self.pageSize = pageSize
    }

    deinit {
        liveTask?.cancel()
    }

    // MARK: - Lifecycle

    /// Loads the first page and starts the live stream. Idempotent — the
    /// list stays mounted across tab switches.
    func start() async {
        guard !hasStarted else { return }
        hasStarted = true
        let generation = fetchGeneration
        if entries.isEmpty { await loadFirstPage() }
        guard generation == fetchGeneration, !Task.isCancelled else { return }
        isLoadingFirstPage = false
        startLiveUpdates()
    }

    func stop() {
        liveTask?.cancel()
        hasStarted = false
        fetchGeneration += 1
        isLoadingNextPage = false
        isLoadingFilter = false
    }

    private func loadFirstPage() async {
        let generation = fetchGeneration
        defer {
            if generation == fetchGeneration { isLoadingFirstPage = false }
        }
        do {
            let page = try await journals.entries(after: nil, limit: pageSize)
            guard generation == fetchGeneration else { return }
            hasMorePages = page.count == pageSize
            loadFailed = false
            mergeLatest(page)
        } catch {
            guard generation == fetchGeneration else { return }
            Self.logger.error("first page failed: \(error.localizedDescription, privacy: .public)")
            loadFailed = true
        }
    }

    /// Retries the failed first page (the live stream from `start()` keeps
    /// running and clears the error on its own if it recovers first).
    func retryFirstPage() async {
        guard loadFailed, !isLoadingFirstPage else { return }
        isLoadingFirstPage = true
        await loadFirstPage()
    }

    /// Mirrors `recentEntries` so creates/edits/deletes show up live.
    private func startLiveUpdates() {
        liveTask = Task { [weak self] in
            guard let stream = self?.journals.recentEntries(limit: self?.pageSize ?? 20) else { return }
            for await latest in stream {
                guard let self, !Task.isCancelled else { return }
                guard !self.isLoadingFilter else { continue }
                self.mergeLatest(latest)
            }
        }
    }

    // MARK: - Pagination

    /// Call when `entry` (the last displayed row) appears.
    ///
    /// A page can add no displayed rows. Keep paging until the list grows
    /// or the backend has no more pages, so later matches stay reachable.
    func loadNextPageIfNeeded(after entry: JournalEntry) async {
        guard entry.id == displayedEntries.last?.id else { return }
        while hasMorePages && !Task.isCancelled {
            let displayedBefore = displayedEntries.count
            guard await loadNextPage() else { return }
            guard hasMorePages, displayedEntries.count == displayedBefore else { return }
        }
    }

    @discardableResult
    func loadNextPage() async -> Bool {
        guard hasMorePages, !isLoadingNextPage, !isLoadingFirstPage, !isLoadingFilter else { return false }
        let generation = fetchGeneration
        let cursor = entries.last?.createdAt
        isLoadingNextPage = true
        defer {
            if generation == fetchGeneration { isLoadingNextPage = false }
        }
        do {
            let page = try await journals.entries(after: cursor, limit: pageSize)
            guard generation == fetchGeneration else { return false }
            hasMorePages = page.count == pageSize
            append(page)
            return true
        } catch {
            guard generation == fetchGeneration else { return false }
            Self.logger.error("next page failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Appends a page, skipping any entry already loaded (an entry can move
    /// across page boundaries while paging).
    private func append(_ page: [JournalEntry]) {
        let loadedIds = Set(entries.map(\.id))
        entries += page.filter { !loadedIds.contains($0.id) }
    }

    // MARK: - Live merge

    /// Merges a `recentEntries` emission into the loaded list.
    ///
    /// Kept deliberately simple: the live stream is authoritative for the
    /// newest `pageSize`-sized window — creates, edits, and deletes there
    /// replace whatever was loaded (newest wins by id). Entries strictly
    /// older than the window's oldest item came from pagination and are
    /// kept as-is; deletions of those older entries are not reflected until
    /// the screen is recreated (acceptable for v1).
    private func mergeLatest(_ latest: [JournalEntry]) {
        // Any emission is authoritative good data (the streams stay silent
        // on backend errors), so it clears a failed first page.
        loadFailed = false
        let latestIds = Set(latest.map(\.id))
        let windowStart = latest.last?.createdAt
        let older = entries.filter { entry in
            guard !latestIds.contains(entry.id) else { return false }
            // Empty stream means the user has no entries at all.
            guard let windowStart else { return false }
            return entry.createdAt < windowStart
        }
        entries = latest + older
    }

    // MARK: - Filtering & search

    /// Start a fresh paged read. Continue past unmatched pages so the empty
    /// state is shown only after the selected type is conclusively absent.
    func selectFilter(_ selected: TypeFilter) async {
        guard filter != selected || loadFailed else { return }
        fetchGeneration += 1
        let generation = fetchGeneration
        filter = selected
        entries = []
        hasMorePages = true
        loadFailed = false
        isLoadingNextPage = false
        isLoadingFirstPage = false
        isLoadingFilter = true
        defer {
            if generation == fetchGeneration { isLoadingFilter = false }
        }

        var cursor: Date?
        repeat {
            do {
                let page = try await journals.entries(after: cursor, limit: pageSize)
                guard generation == fetchGeneration else { return }
                hasMorePages = page.count == pageSize
                append(page)
                cursor = page.last?.createdAt
                if page.isEmpty { hasMorePages = false }
            } catch {
                guard generation == fetchGeneration else { return }
                Self.logger.error("filter load failed: \(error.localizedDescription, privacy: .public)")
                loadFailed = true
                return
            }
        } while hasMorePages && displayedEntries.isEmpty
    }

    /// Loaded entries after the type filter is applied.
    var displayedEntries: [JournalEntry] {
        entries.filter { matchesFilter($0) }
    }

    /// True when the empty result comes from an active filter rather than an empty journal.
    var isFilteredEmpty: Bool {
        displayedEntries.isEmpty && !entries.isEmpty && !hasMorePages && !isLoadingFilter && !loadFailed
    }

    private func matchesFilter(_ entry: JournalEntry) -> Bool {
        switch filter {
        case .all: return true
        case .type(let type): return entry.type == type
        case .withPrompt: return entry.promptText != nil
        }
    }

    // MARK: - Date grouping

    /// Displayed entries grouped into "Today", "This Week", then "Month Year"
    /// sections (entries are newest-first, so section keys are monotonic).
    var sections: [EntrySection] { sections(including: []) }

    func sections(including local: [JournalEntry]) -> [EntrySection] {
        let calendar = Calendar.current
        let now = Date()
        var ordered: [(title: String, entries: [JournalEntry])] = []

        for entry in (displayedEntries + local).sorted(by: { $0.createdAt > $1.createdAt }) {
            let title = sectionTitle(for: entry.createdAt, now: now, calendar: calendar)
            if let last = ordered.indices.last, ordered[last].title == title {
                ordered[last].entries.append(entry)
            } else {
                ordered.append((title, [entry]))
            }
        }
        return ordered.map { EntrySection(title: $0.title, entries: $0.entries) }
    }

    private func sectionTitle(for date: Date, now: Date, calendar: Calendar) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            return "Today"
        }
        if calendar.isDate(date, equalTo: now, toGranularity: .weekOfYear) {
            return "This Week"
        }
        return date.formatted(.dateTime.month(.wide).year())
    }
}
