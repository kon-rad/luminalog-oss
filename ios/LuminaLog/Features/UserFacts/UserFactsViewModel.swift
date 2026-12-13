import Foundation
import OSLog

/// Backs "Memory". Every edit here is authoritative: it sets `userAuthored`,
/// so extraction can never rewrite the fact afterwards (see `UserFactMerger`).
/// Dependencies are closures so tests need no Firebase.
@MainActor
final class UserFactsViewModel: ObservableObject {

    enum LoadState: Equatable { case loading, loaded, failed }

    enum MemoryFilter: Hashable, Identifiable {
        case all
        case facts
        case memories
        case category(UserFactCategory)

        var id: String {
            switch self {
            case .all: return "all"
            case .facts: return "facts"
            case .memories: return "memories"
            case .category(let cat): return "cat:\(cat.rawValue)"
            }
        }

        var title: String {
            switch self {
            case .all: return "All"
            case .facts: return "Facts"
            case .memories: return "Memories"
            case .category(let cat):
                switch cat {
                case .person: return "People"
                case .place: return "Places"
                case .work: return "Work"
                case .interest: return "Interests"
                case .goal: return "Goals"
                case .identity: return "Identity"
                case .event: return "Events"
                }
            }
        }

        static var allTabs: [MemoryFilter] {
            [.all, .facts, .memories] + UserFactCategory.allCases.map { .category($0) }
        }
    }

    struct Section: Identifiable, Equatable {
        let category: UserFactCategory
        let facts: [UserFact]
        var id: String { category.rawValue }
    }

    enum SortMode: String, CaseIterable, Identifiable {
        case category, importance
        var id: String { rawValue }
        var label: String { self == .category ? "Category" : "Importance" }
    }

    struct Progress: Equatable {
        let read: Int
        let total: Int
    }

    struct Source: Identifiable, Equatable {
        let ref: EvidenceRef
        let title: String
        let subtitle: String?
        /// nil when the underlying entry or chat has been deleted.
        let date: Date?
        let hasCognitiveMap: Bool
        let linkedBeatText: String?
        let journalTitle: String?

        var id: String { ref.encoded }
        var exists: Bool { date != nil }
    }

    @Published private(set) var loadState: LoadState = .loading
    @Published private(set) var facts: [UserFact] = []
    @Published private(set) var learning = true
    @Published private(set) var progress: Progress?
    @Published private(set) var hasEntries = false
    @Published var filter: MemoryFilter = .all
    @Published var sort: SortMode = .category
    @Published var errorMessage: String?

    private let repository: UserFactRepository
    private let loadEntries: @MainActor () async throws -> [JournalEntry]
    private let loadChats: @MainActor () async throws -> [Chat]
    private let consent: @MainActor () -> Bool
    private let reconcile: @MainActor () async -> Int
    /// Tells a run in flight to stop writing (`UserFactReconciler.pause()`).
    private let pauseLearning: @MainActor () -> Void
    private let now: @MainActor () -> Date
    private let makeId: () -> String
    private var entriesById: [String: JournalEntry] = [:]
    private var chatsById: [String: Chat] = [:]
    private var didStart = false

    init(
        repository: UserFactRepository,
        loadEntries: @escaping @MainActor () async throws -> [JournalEntry],
        loadChats: @escaping @MainActor () async throws -> [Chat] = { [] },
        hasConsent: @escaping @MainActor () -> Bool,
        reconcile: @escaping @MainActor () async -> Int,
        pauseLearning: @escaping @MainActor () -> Void = {},
        now: @escaping @MainActor () -> Date = Date.init,
        makeId: @escaping () -> String = { UUID().uuidString }
    ) {
        self.repository = repository
        self.loadEntries = loadEntries
        self.loadChats = loadChats
        self.consent = hasConsent
        self.reconcile = reconcile
        self.pauseLearning = pauseLearning
        self.now = now
        self.makeId = makeId
    }

    /// Production wiring. `reconcile` returns the number of batches read, so the screen
    /// reloads only when something could have changed.
    convenience init(services: AppServices) {
        let reconciler = services.userFactReconciler
        self.init(
            repository: services.userFacts,
            loadEntries: { [journals = services.journals] in try await journals.fetchAllEntries() },
            loadChats: { [chats = services.chats] in try await chats.fetchAllChatsWithSource().chats },
            hasConsent: { [consentStore = services.consentStore] in consentStore.hasConsentedAI },
            reconcile: { await reconciler?.run(budget: UserFactReconciler.screenBudget, force: true).batches ?? 0 },
            pauseLearning: { reconciler?.pause() }
        )
    }

    var hasConsent: Bool { consent() }

    private func matchesFilter(_ fact: UserFact) -> Bool {
        guard fact.status == .active else { return false }
        switch filter {
        case .all: return true
        case .category(let selected): return fact.category == selected
        case .facts: return fact.memoryKind == .semantic
        case .memories: return fact.memoryKind == .episodic
        }
    }

    private func byImportance(_ list: [UserFact]) -> [UserFact] {
        let currentNow = now()
        return list.sorted { lhs, rhs in
            let li = lhs.effectiveImportance(now: currentNow)
            let ri = rhs.effectiveImportance(now: currentNow)
            if li != ri { return li > ri }
            return lhs.lastConfirmedAt > rhs.lastConfirmedAt
        }
    }

    /// One flat list across every category, most important first (sort mode "Importance").
    var importanceSorted: [UserFact] {
        byImportance(facts.filter(matchesFilter))
    }

    var sections: [Section] {
        UserFactCategory.allCases.compactMap { category in
            let list = byImportance(facts.filter { $0.category == category && matchesFilter($0) })
            return list.isEmpty ? nil : Section(category: category, facts: list)
        }
    }

    /// Active items extracted from a specific journal entry, filtered by memory kind
    /// and ordered by effective importance.
    /// Active extracted items by kind, for the totals line.
    var totals: (facts: Int, memories: Int) {
        let active = facts.filter { $0.status == .active }
        return (active.filter { $0.memoryKind == .semantic }.count, active.filter { $0.memoryKind == .episodic }.count)
    }

    func activeItems(forEntryId entryId: String, kind: UserFactMemoryKind) -> [UserFact] {
        let currentNow = now()
        return facts
            .filter { $0.status == .active && $0.memoryKind == kind && $0.citesJournal(entryId: entryId) }
            .sorted { lhs, rhs in
                let li = lhs.effectiveImportance(now: currentNow)
                let ri = rhs.effectiveImportance(now: currentNow)
                if li != ri { return li > ri }
                return lhs.lastConfirmedAt > rhs.lastConfirmedAt
            }
    }

    var proposals: [UserFact] {
        facts.filter { $0.status == .active && $0.proposal != nil }
    }

    var history: [UserFact] {
        facts.filter { $0.status == .invalidated }
            .sorted { ($0.validTo ?? .distantPast) > ($1.validTo ?? .distantPast) }
    }

    /// True when there is nothing to show: tombstones don't count.
    var isEmpty: Bool { !facts.contains { $0.status != .rejected } }

    func fact(id: String) -> UserFact? { facts.first { $0.id == id } }

    /// The sources a fact rests on (journal entries, voice calls, text chats, Life Story
    /// sittings), newest first.
    func sources(for fact: UserFact) -> [Source] {
        fact.evidence.reversed().map { raw in
            let ref = EvidenceRef(encoded: raw)
            switch ref.kind {
            case .journal:
                guard let entry = entriesById[ref.id] else {
                    return Source(ref: ref, title: "Entry deleted", subtitle: nil, date: nil,
                                  hasCognitiveMap: false, linkedBeatText: nil, journalTitle: nil)
                }
                let hasMap = entry.cognitiveMap?.map.drawnBeats.isEmpty == false
                let explicitBeat = fact.beatLinks.first { $0.entryId == entry.id }?.beatText
                let fallbackBeat = explicitBeat ?? (hasMap ? FactBeatLinker.matchingBeats(for: fact, in: entry).first?.text : nil)
                return Source(
                    ref: ref,
                    title: entry.title.isEmpty ? "Untitled" : entry.title,
                    subtitle: nil,
                    date: entry.createdAt,
                    hasCognitiveMap: hasMap,
                    linkedBeatText: fallbackBeat,
                    journalTitle: nil
                )

            case .voiceCall:
                guard let chat = chatsById[ref.id] else {
                    return Source(ref: ref, title: "Voice call deleted", subtitle: nil, date: nil,
                                  hasCognitiveMap: false, linkedBeatText: nil, journalTitle: nil)
                }
                return Source(
                    ref: ref,
                    title: chat.title.isEmpty ? "Voice call" : chat.title,
                    subtitle: nil,
                    date: chat.createdAt,
                    hasCognitiveMap: false,
                    linkedBeatText: nil,
                    journalTitle: chat.journalTitle
                )

            case .textChat:
                guard let chat = chatsById[ref.id] else {
                    return Source(ref: ref, title: "Chat deleted", subtitle: nil, date: nil,
                                  hasCognitiveMap: false, linkedBeatText: nil, journalTitle: nil)
                }
                return Source(
                    ref: ref,
                    title: chat.title.isEmpty ? "Text chat" : chat.title,
                    subtitle: chat.journalTitle,
                    date: chat.createdAt,
                    hasCognitiveMap: false,
                    linkedBeatText: nil,
                    journalTitle: chat.journalTitle
                )

            case .lifeStory:
                guard let chat = chatsById[ref.id] else {
                    return Source(ref: ref, title: "Life story deleted", subtitle: nil, date: nil,
                                  hasCognitiveMap: false, linkedBeatText: nil, journalTitle: nil)
                }
                let title: String
                if let section = chat.interviewSection, !section.isEmpty {
                    title = "Life story \u{00B7} Part \(section)"
                } else {
                    title = chat.title.isEmpty ? "Life story" : chat.title
                }
                return Source(
                    ref: ref,
                    title: title,
                    subtitle: nil,
                    date: chat.createdAt,
                    hasCognitiveMap: false,
                    linkedBeatText: nil,
                    journalTitle: nil
                )
            }
        }
    }

    /// The screen's `.task`. Runs `start()` on the first appearance only: `.task` fires
    /// again on every back navigation, and pull to refresh is the explicit trigger.
    func appear() async {
        guard !didStart else { return }
        didStart = true
        await start()
    }

    /// First appearance and pull to refresh: show what is stored, then read a little more.
    func start() async {
        await load()
        guard loadState == .loaded, learning, hasConsent else { return }
        if await reconcile() > 0 { await load() }
    }

    func load() async {
        do {
            let all = try await repository.all()
            let state = try await repository.state()
            let entries = (try? await loadEntries()) ?? []
            let chats = (try? await loadChats()) ?? []
            entriesById = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            chatsById = Dictionary(chats.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            facts = all
            learning = state.learning
            hasEntries = !entries.isEmpty || !chats.isEmpty
            let date = now()
            let readable = entries.filter { UserFactPlanner.isEligible($0, now: date) }
            let read = readable.filter { entry in
                let ref = EvidenceRef(kind: .journal, id: entry.id)
                return UserFactPlanner.storedStamp(for: ref, in: state.processed) != nil
                    || UserFactPlanner.storedStamp(for: ref, in: state.skipped) != nil
            }.count
            progress = (learning && !readable.isEmpty) ? Progress(read: read, total: readable.count) : nil
            // Counts only: how many entries from the last two weeks any active fact cites.
            let active = all.filter { $0.status == .active }
            let recent = entries.filter { $0.createdAt >= date.addingTimeInterval(-14 * 86_400) }
            let recentCited = recent.filter { entry in active.contains { $0.citesJournal(entryId: entry.id) } }.count
            Logger(subsystem: "com.konradgnat.luminalog", category: "user-facts")
                .info("memory screen: active \(active.count) semantic \(active.filter { $0.memoryKind == .semantic }.count) episodic \(active.filter { $0.memoryKind == .episodic }.count) recentEntries \(recent.count) recentCited \(recentCited) readable \(readable.count) read \(read)")
            loadState = .loaded
        } catch {
            loadState = .failed
        }
    }

    // MARK: - Edits (all authoritative)

    func add(
        category: UserFactCategory,
        subject: String,
        statement: String,
        validFrom: Date?,
        importance: Int = 8,
        memoryKind: UserFactMemoryKind = .semantic
    ) async {
        let stamp = now()
        await persist(UserFact(
            id: makeId(), category: category, subject: Self.clean(subject), statement: Self.clean(statement),
            status: .active, origin: .user, userAuthored: true, evidence: [],
            firstObservedAt: stamp, lastConfirmedAt: stamp, validFrom: validFrom, validTo: nil,
            supersededBy: nil, proposal: nil, createdAt: stamp, updatedAt: stamp,
            model: "", promptVersion: UserFactPlanner.promptVersion,
            memoryKind: memoryKind, importance: max(1, min(10, importance)), beatLinks: []
        ))
    }

    func edit(
        _ fact: UserFact,
        category: UserFactCategory,
        subject: String,
        statement: String,
        validFrom: Date?,
        importance: Int? = nil,
        memoryKind: UserFactMemoryKind? = nil
    ) async {
        var changed = fact
        changed.category = category
        changed.subject = Self.clean(subject)
        changed.statement = Self.clean(statement)
        changed.validFrom = validFrom
        if let importance { changed.importance = max(1, min(10, importance)) }
        if let memoryKind { changed.memoryKind = memoryKind }
        await persist(authored(changed))
    }

    /// "Not true anymore". The end date is clamped so it never precedes the start.
    func markNotTrue(_ fact: UserFact, endedOn date: Date) async {
        var changed = fact
        changed.status = .invalidated
        changed.validTo = max(date, fact.validFrom ?? date)
        await persist(authored(changed))
    }

    /// "Still true".
    func restore(_ fact: UserFact) async {
        var changed = fact
        changed.status = .active
        changed.validTo = nil
        changed.supersededBy = nil
        await persist(authored(changed))
    }

    /// A tombstone: hidden everywhere, and sent to the model as "never add this".
    func delete(_ fact: UserFact) async {
        var changed = fact
        changed.status = .rejected
        await persist(authored(changed))
    }

    func acceptProposal(_ fact: UserFact) async {
        guard let proposal = fact.proposal else { return }
        var changed = fact
        switch proposal.kind {
        case .update:
            if let statement = proposal.statement { changed.statement = statement }
        case .invalidate:
            changed.status = .invalidated
            changed.validTo = max(proposal.validTo ?? now(), fact.validFrom ?? .distantPast)
        }
        changed.evidence = UserFactMerger.appendingEvidence(fact.evidence, proposal.evidence)
        await persist(authored(changed))
    }

    func dismissProposal(_ fact: UserFact) async {
        await persist(authored(fact))
    }

    func setLearning(_ on: Bool) async {
        if !on { pauseLearning() }
        do {
            var state = try await repository.state()
            state.learning = on
            try await repository.saveState(state)
            learning = on
        } catch {
            errorMessage = "Couldn't save that. Try again."
            return
        }
        if on { await start() }
    }

    func forgetEverything() async {
        pauseLearning()
        do {
            try await repository.saveState(UserFactExtractionState(learning: false,
                                                                   promptVersion: UserFactPlanner.promptVersion))
            try await repository.deleteAll()
            facts = []
            learning = false
            progress = nil
        } catch {
            errorMessage = "Couldn't delete everything. Try again."
        }
    }

    // MARK: - Private

    private func authored(_ fact: UserFact) -> UserFact {
        var changed = fact
        changed.userAuthored = true
        changed.proposal = nil
        changed.updatedAt = now()
        return changed
    }

    private func persist(_ fact: UserFact) async {
        do {
            try await repository.save(fact)
            if let index = facts.firstIndex(where: { $0.id == fact.id }) {
                facts[index] = fact
            } else {
                facts.append(fact)
            }
        } catch {
            errorMessage = "Couldn't save that. Try again."
        }
    }

    private static func clean(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Display strings for facts. Pure; the timezone is a parameter for tests.
enum UserFactFormat {

    private static func formatter(_ format: String, _ timeZone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = format
        return formatter
    }

    /// "12 Sep 2026".
    static func day(_ date: Date, timeZone: TimeZone = .current) -> String {
        formatter("d MMM yyyy", timeZone).string(from: date)
    }

    /// The row caption: provenance for the user's own facts, dates for extracted ones.
    static func caption(for fact: UserFact, timeZone: TimeZone = .current) -> String {
        if fact.userAuthored { return fact.origin == .user ? "Added by you" : "Edited by you" }
        let since = fact.validFrom.map { "Since \(formatter("MMM yyyy", timeZone).string(from: $0))" }
        let last = "last mentioned \(day(fact.lastConfirmedAt, timeZone: timeZone))"
        return [since, last].compactMap { $0 }.joined(separator: " \u{00B7} ")
    }

    /// "Mar to Jun 2026", "Mar 2026 to Feb 2027", "Until Feb 2027".
    static func span(for fact: UserFact, timeZone: TimeZone = .current) -> String {
        let monthYear = formatter("MMM yyyy", timeZone)
        guard let end = fact.validTo else {
            return fact.validFrom.map { "Since \(monthYear.string(from: $0))" } ?? ""
        }
        guard let start = fact.validFrom else { return "Until \(monthYear.string(from: end))" }
        let year = formatter("yyyy", timeZone)
        if year.string(from: start) == year.string(from: end) {
            return "\(formatter("MMM", timeZone).string(from: start)) to \(monthYear.string(from: end))"
        }
        return "\(monthYear.string(from: start)) to \(monthYear.string(from: end))"
    }
}
