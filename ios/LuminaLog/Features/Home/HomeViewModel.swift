import Foundation
import OSLog
import Combine

/// One row in the Home recent list: a committed/processing entry or a local draft.
enum HomeListItem: Identifiable, Equatable {
    case entry(JournalEntry)
    case draft(DraftEntry)

    var id: String {
        switch self {
        case .entry(let e): return e.id
        case .draft(let d): return d.draftId
        }
    }

    /// Sort key: entries by createdAt, drafts by updatedAt.
    var sortDate: Date {
        switch self {
        case .entry(let e): return e.createdAt
        case .draft(let d): return d.updatedAt
        }
    }
}

/// Drives the Home screen (design §2): live recent entries, live profile
/// (greeting + stats), and the daily prompt hero card.
@MainActor
final class HomeViewModel: ObservableObject {

    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "home")

    /// How many entries the "Recent entries" section shows (design §2).
    static let recentLimit = 10

    /// Daily prompt carousel state.
    enum PromptState: Equatable {
        case loading
        case loaded([DailyPromptItem])
    }

    /// nil while the first emission is in flight (skeleton state).
    @Published private(set) var recentEntries: [JournalEntry]?
    @Published private(set) var profile: UserProfile?
    @Published private(set) var promptState: PromptState = .loading
    /// All entries created today (user timezone): the source of truth for the
    /// self-healing "words journaled today" recompute. Empty until the stream
    /// first emits (subscribed once the profile timezone is known).
    @Published private(set) var todaysEntries: [JournalEntry] = []
    /// Messages from chats and voice calls active today (only user messages count
    /// toward the daily 700-word goal).
    @Published private(set) var todaysChatMessages: [ChatMessage] = []

    @Published var showMilestone = false
    /// The "yyyy-MM-dd" the goal was reached, for popup copy. Set when the
    /// coordinator fires.
    @Published private(set) var milestoneEarnedDate: String?
    @Published var showReport = false
    /// Set to true when the user taps "Generate" in the milestone sheet so
    /// the report sheet is presented after the milestone sheet fully dismisses.
    @Published var pendingShowReport = false

    private let journals: JournalRepository
    private let profiles: ProfileRepository
    private let chats: ChatRepository?
    private let promptNow: () -> Date
    private let ai: AIService
    private let dailyReports: DailyReportRepository
    private let activity: AppActivityMonitor
    private let drafts: DraftStore
    private let currentUserId: String?
    private let recording = RecordingState.shared
    private var coordinator: MilestoneCoordinator?
    private var recordingCancellable: AnyCancellable?
    private var activityCancellable: AnyCancellable?
    private var draftsCancellable: AnyCancellable?

    private var entriesTask: Task<Void, Never>?
    private var profileTask: Task<Void, Never>?
    /// Live stream of today's entries, subscribed once the profile timezone is
    /// known (so the query's day boundary matches the user's timezone).
    private var todayTask: Task<Void, Never>?
    private var todayChatsTask: Task<Void, Never>?
    private var todaySubscribed = false
    /// The latest per-emission daily-prompt resolution, tracked so deinit
    /// cancels an in-flight AI fetch instead of leaking it.
    private var promptResolutionTask: Task<Void, Never>?

    /// In-memory cache for the prompts fetched from the AI service, so the
    /// service is called at most once per screen lifetime.
    private var fetchedPrompts: [DailyPromptItem]?
    private var isResolvingPrompt = false

    private var hasStarted = false

    /// The merged recent list (entries + drafts). nil while the first entries
    /// emission is in flight (skeleton state).
    @Published private(set) var listItems: [HomeListItem]?

    init(journals: JournalRepository, profiles: ProfileRepository, ai: AIService, dailyReports: DailyReportRepository, activity: AppActivityMonitor, drafts: DraftStore, chats: ChatRepository? = nil, currentUserId: String? = nil, promptNow: @escaping () -> Date = Date.init) {
        self.promptNow = promptNow
        self.activity = activity
        self.journals = journals
        self.profiles = profiles
        self.chats = chats
        self.ai = ai
        self.dailyReports = dailyReports
        self.drafts = drafts
        self.currentUserId = currentUserId
    }

    deinit {
        entriesTask?.cancel()
        profileTask?.cancel()
        todayTask?.cancel()
        todayChatsTask?.cancel()
        promptResolutionTask?.cancel()
        recordingCancellable = nil
        activityCancellable = nil
        draftsCancellable = nil
    }

    // MARK: - Lifecycle

    func stop() {
        hasStarted = false
        entriesTask?.cancel()
        profileTask?.cancel()
        todayTask?.cancel()
        todayChatsTask?.cancel()
        todaySubscribed = false
    }

    /// Starts the streams. Idempotent, Home stays mounted across tab
    /// switches, so this runs once per signed-in session.
    func start() {
        guard !hasStarted else { return }
        hasStarted = true

        // Bridge the legacy recording flag into the shared monitor.
        recordingCancellable = recording.$isRecording
            .receive(on: RunLoop.main)
            .sink { [weak self] isRec in self?.activity.setRecording(isRec) }

        // Re-evaluate the milestone whenever the interruption gate changes.
        activityCancellable = activity.objectWillChange
            .receive(on: RunLoop.main)            // value is settled on the next runloop tick
            .sink { [weak self] in
                guard let self else { return }
                self.coordinator?.update(goalWords: self.goalProgressWords, canPresent: self.activity.canPresentInterruption)
            }

        draftsCancellable = drafts.$drafts
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.recomputeList() }

        entriesTask = Task { [weak self] in
            guard let stream = self?.journals.recentEntries(limit: Self.recentLimit) else { return }
            for await entries in stream {
                guard let self, !Task.isCancelled else { return }
                self.recentEntries = entries
                self.activity.setProcessingEntry(Self.anyProcessing(entries))
                self.recomputeList()
            }
        }

        profileTask = Task { [weak self] in
            guard let stream = self?.profiles.profile() else { return }
            for await profile in stream {
                guard let self, !Task.isCancelled else { return }
                self.profile = profile
                self.subscribeTodayEntriesIfNeeded()
                self.handleProfileUpdate()
                // Resolve off the stream loop so a slow AI fetch never
                // blocks later profile emissions.
                self.promptResolutionTask = Task { await self.resolveDailyPromptIfNeeded() }
            }
        }
    }

    /// Subscribes the today-entries stream once, using the user's timezone from
    /// the first profile emission (so the query's midnight boundary matches the
    /// user's timezone). Each emission refreshes the goal ring and re-evaluates
    /// the milestone gate.
    private func subscribeTodayEntriesIfNeeded() {
        guard !todaySubscribed, let profile else { return }
        todaySubscribed = true
        let timezone = TimeZone(identifier: profile.timezone) ?? .current
        todayTask = Task { [weak self] in
            guard let stream = self?.journals.entriesToday(timezone: timezone) else { return }
            for await entries in stream {
                guard let self, !Task.isCancelled else { return }
                self.todaysEntries = entries
                self.coordinator?.update(goalWords: self.goalProgressWords, canPresent: self.activity.canPresentInterruption)
            }
        }
        if let chats {
            todayChatsTask = Task { [weak self] in
                for await page in chats.window(.today(timezone)) {
                    guard let self, !Task.isCancelled else { return }
                    let msgs = await TodayWords.loadTodaysChatMessages(
                        from: page.chats,
                        repository: chats,
                        timezone: timezone
                    )
                    guard !Task.isCancelled else { return }
                    self.todaysChatMessages = msgs
                    self.coordinator?.update(goalWords: self.goalProgressWords, canPresent: self.activity.canPresentInterruption)
                }
            }
        }
    }

    // MARK: - Milestone + daily report

    var todayKeyPublic: String { todayKey() }

    /// "yyyy-MM-dd" in the user's timezone.
    private func todayKey() -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        if let tz = TimeZone(identifier: profile?.timezone ?? "") { f.timeZone = tz }
        return f.string(from: Date())
    }

    private func handleProfileUpdate() {
        if coordinator == nil, let id = profile?.id {
            let c = MilestoneCoordinator(uid: id, target: goalTarget, today: { [weak self] in self?.todayKey() ?? "" })
            c.onShouldPresent = { [weak self] earnedDate in
                guard let self else { return }
                self.milestoneEarnedDate = earnedDate
                self.showMilestone = true
            }
            coordinator = c
        }
        coordinator?.update(goalWords: goalProgressWords, canPresent: activity.canPresentInterruption)
    }

    /// Whether the milestone is being shown on the same day it was earned.
    var milestoneEarnedToday: Bool {
        milestoneEarnedDate == nil || milestoneEarnedDate == todayKey()
    }

    /// True when any entry is still in a non-settled processing state, so the
    /// milestone popup waits until uploads/transcriptions finish.
    ///
    /// Uses the reconciled `activityState` rather than the raw `processingStatus`
    /// field: server-side transcription completes by setting `transcriptStatus
    /// = .ready` but never clears the `.transcribing` `processingStatus` the
    /// finalizer wrote. Reading the raw field left the gate stuck closed forever
    /// after any voice/video entry, so the milestone popup could never present.
    static func anyProcessing(_ entries: [JournalEntry]) -> Bool {
        entries.contains { entry in
            switch entry.activityState {
            case .processing, .uploading, .saving, .transcribing:
                return true
            case .idle, .failed:
                return false
            }
        }
    }

    func savedDraft(id: String) -> DraftEntry? {
        guard let currentUserId else { return nil }
        return drafts.drafts.first {
            $0.draftId == id && $0.handedOff && $0.ownerUserId == currentUserId
        }
    }

    /// Merges entries and drafts into one list, newest first.
    static func mergeListItems(entries: [JournalEntry], drafts: [DraftEntry], currentUserId: String? = nil) -> [HomeListItem] {
        let entryIds = Set(entries.map(\.id))
        let visible = drafts.filter { draft in
            if !draft.handedOff { return true }
            guard let currentUserId, draft.ownerUserId == currentUserId else { return false }
            return !entryIds.contains(draft.draftId)
        }
        return (entries.map(HomeListItem.entry) + visible.map(HomeListItem.draft))
            .sorted { $0.sortDate > $1.sortDate }
    }

    private func recomputeList() {
        let visibleDrafts = drafts.drafts.contains { $0.handedOff && $0.ownerUserId != nil && $0.ownerUserId == currentUserId }
        guard recentEntries != nil || visibleDrafts else { return }
        listItems = Self.mergeListItems(entries: recentEntries ?? [], drafts: drafts.drafts, currentUserId: currentUserId)
    }

    /// Discard passthrough used by the Home context menu action.
    func discardDraft(_ draftId: String) { drafts.delete(draftId) }

    // MARK: - Greeting

    /// Warm, time-aware greeting using the first name ("Good morning, Demo").
    var greeting: String {
        let salutation: String
        switch Calendar.current.component(.hour, from: Date()) {
        case 0..<12: salutation = "Good morning"
        case 12..<17: salutation = "Good afternoon"
        default: salutation = "Good evening"
        }
        if let firstName, !firstName.isEmpty {
            return "\(salutation), \(firstName)"
        }
        return salutation
    }

    private var firstName: String? {
        profile?.displayName
            .split(separator: " ")
            .first
            .map(String.init)
    }

    // MARK: - Daily goal progress

    var goalTarget: Int { DailyGoal.wordTarget }

    /// Words journaled today (user timezone), recomputed from today's entries so
    /// it self-heals across a failed-then-retried transcription, edits, and
    /// deletes. The day boundary re-evaluates against the current moment, so it
    /// resets correctly at midnight without any cached goal-day state.
    var goalProgressWords: Int {
        let timezone = TimeZone(identifier: profile?.timezone ?? "") ?? .current
        return TodayWords.total(
            from: todaysEntries,
            chatMessages: todaysChatMessages,
            timezone: timezone,
            now: Date()
        )
    }

    var goalMet: Bool { goalProgressWords >= goalTarget }

    /// 0...1 progress fraction for the goal ring/bar.
    var goalFraction: Double {
        guard goalTarget > 0 else { return 0 }
        return min(1, Double(goalProgressWords) / Double(goalTarget))
    }

    /// Trailing label: remaining words, or a met confirmation.
    var goalProgressLabel: String {
        goalMet ? "Goal met" : "\(max(0, goalTarget - goalProgressWords)) words to go"
    }

    // MARK: - Daily prompt

    /// Uses `profile.dailyPrompt` when it was generated today (user's
    /// timezone); otherwise asks the AI service once and caches the result
    /// in memory.
    ///
    /// Home also checks local day rollover on foreground and once a minute.
    private func resolveDailyPromptIfNeeded() async {
        if let prompts = todaysProfilePrompts() {
            promptState = .loaded(prompts)
            return
        }
        if let fetchedPrompts {
            promptState = .loaded(fetchedPrompts)
            return
        }
        guard !isResolvingPrompt else { return }
        isResolvingPrompt = true
        defer { isResolvingPrompt = false }
        do {
            // Home asks for the day's prompts by itself: automatic work.
            let prompts = try await AIRequestContext.$origin.withValue(.background) {
                try await ai.dailyPrompt()
            }
            guard !prompts.isEmpty else {
                if case .loading = promptState { promptState = .loaded(Self.fallbackPrompts) }
                return
            }
            fetchedPrompts = prompts
            // A profile prompt that arrived while fetching wins.
            if case .loading = promptState {
                promptState = .loaded(prompts)
            }
            // Persist so subsequent app launches skip the LLM call.
            if var updated = profile {
                updated.dailyPrompt = UserProfile.DailyPrompt(items: prompts, date: promptNow())
                try? await profiles.update(updated)
            }
        } catch {
            Self.logger.error("dailyPrompt failed: \(error.localizedDescription, privacy: .public)")
            if case .loading = promptState {
                promptState = .loaded(Self.fallbackPrompts)
            }
        }
    }

    /// Shown when the AI service fails and there is no cached set for today.
    private static let fallbackPrompts: [DailyPromptItem] = StoryPromptType.allCases.map(\.fallback)

    /// The profile's cached prompts, only if their date is today in the user's timezone.
    private func todaysProfilePrompts() -> [DailyPromptItem]? {
        guard let profile, let dailyPrompt = profile.dailyPrompt else { return nil }
        var calendar = Calendar.current
        if let timezone = TimeZone(identifier: profile.timezone) {
            calendar.timeZone = timezone
        }
        guard calendar.isDate(dailyPrompt.date, inSameDayAs: promptNow()) else { return nil }
        let items = dailyPrompt.items
        // An old cached area set must not hide the new Story carousel all day.
        let types = Set(items.compactMap(\.storyType))
        return types.count == StoryPromptType.allCases.count ? items : nil
    }

    /// The first resolved prompt's text, if any, used to seed the Create flow
    /// from the empty state. The carousel itself seeds from the visible card.
    var currentPromptText: String? {
        if case .loaded(let prompts) = promptState { return prompts.first?.text }
        return nil
    }

    // MARK: - Daily Story prompt

    private var storyRotation: StoryPromptRotation? {
        guard let profile else { return nil }
        var calendar = Calendar.current
        calendar.timeZone = TimeZone(identifier: profile.timezone) ?? .current
        return StoryPromptRotation(userID: profile.id, calendar: calendar)
    }

    var displayedPrompts: [DailyPromptItem] {
        guard case .loaded(let prompts) = promptState else { return [] }
        return StoryPromptType.allCases.map { type in
            prompts.first { $0.storyType == type.rawValue } ?? type.fallback
        }
    }

    private var lastPromptDay: String?
    func refreshPromptDay() async {
        guard let key = storyRotation?.dayKey(promptNow()) else { return }
        defer { lastPromptDay = key }
        guard let previous = lastPromptDay, previous != key else { return }
        fetchedPrompts = nil
        promptState = .loading
        await resolveDailyPromptIfNeeded()
    }

}
