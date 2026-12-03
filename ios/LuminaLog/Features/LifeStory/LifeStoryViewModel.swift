import Foundation
import OSLog

/// Backs the Life Story screens: loads the interview script from the server and
/// groups the user's interview sittings (voice chats) into interviews.
@MainActor
final class LifeStoryViewModel: ObservableObject {

    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "life-story")

    /// Where the script comes from. The app passes the API call; tests pass a stub.
    typealias ScriptLoader = () async throws -> LifeInterviewScript

    @Published private(set) var script: LifeInterviewScript?
    /// Shown with a retry button when the script cannot be loaded.
    @Published private(set) var loadError: String?
    @Published private(set) var isLoadingScript = false
    @Published private(set) var deleteError: String?
    /// Newest interview first.
    @Published private(set) var interviews: [LifeInterview] = []

    @Published private(set) var passages: [LifeStoryPassage] = []
    @Published private(set) var isLoadingPassages = true
    @Published private var messagesBySitting: [String: [ChatMessage]] = [:]
    private var transcriptTasks: [String: Task<Void, Never>] = [:]
    private var deletingInterviewIds: Set<String> = []

    private var edition: LifeStoryEdition?
    private var editionTask: Task<Void, Never>?
    private var editionRevision: String?
    @Published private(set) var isEditingStory = false

    typealias CompletedWriter = (LifeInterview, [String: [ChatMessage]]) async throws -> LifeStoryEdition.Section
    @Published private(set) var completedStories: [String: LifeStoryEdition.Section] = [:]
    @Published private(set) var generatingStoryIDs: Set<String> = []
    @Published private(set) var failedStoryIDs: Set<String> = []
    private var completedWriter: CompletedWriter?
    private var storyRevisions: [String: String] = [:]
    private var storyTasks: [String: Task<Void, Never>] = [:]

    private var labels = LifeInterviewLabels()
    private let chats: ChatRepository
    private let loadScript: ScriptLoader
    private var chatsTask: Task<Void, Never>?

    init(chats: ChatRepository, completedWriter: CompletedWriter? = nil, loadScript: @escaping ScriptLoader) {
        self.completedWriter = completedWriter
        self.chats = chats
        self.loadScript = loadScript
    }

    convenience init(services: AppServices) {
        let api = services.api
        self.init(chats: services.chats) {
            guard let api else { throw LifeStoryError.unavailable }
            return try await api.get(path: "/v1/ai/voice-turn/interview-script")
        }
        labels = LifeInterviewLabels(accountId: services.auth.currentUserId, defaults: .standard)
        edition = LifeStoryEdition(services: services)
        if let edition { completedWriter = edition.completedStory }
    }

    deinit {
        editionTask?.cancel()
        for task in storyTasks.values { task.cancel() }
        chatsTask?.cancel()
        for task in transcriptTasks.values { task.cancel() }
    }

    /// Loads the script and starts following the user's chats. Idempotent.
    func start() async {
        if chatsTask == nil {
            let stream = chats.chats()
            chatsTask = Task { [weak self] in
                for await all in stream {
                    guard let self, !Task.isCancelled else { return }
                    self.followSittings(in: all)
                }
            }
        }
        if script == nil { await reloadScript() }
    }

    func reloadScript() async {
        guard !isLoadingScript else { return }
        isLoadingScript = true
        loadError = nil
        defer { isLoadingScript = false }
        do {
            script = try await loadScript()
            rebuildPassages()
        } catch {
            Self.logger.error("interview script failed to load: \(error.localizedDescription, privacy: .public)")
            loadError = "The interview couldn't be loaded. Check your connection and try again."
        }
    }

    func messages(for sittingId: String) -> [ChatMessage]? {
        messagesBySitting[sittingId]
    }

    func passage(interviewId: String, sectionKey: String) -> LifeStoryPassage? {
        passages.first { $0.interviewId == interviewId && $0.sectionKey == sectionKey }
    }

    private func followSittings(in all: [Chat]) {
        interviews = labels.applying(to: LifeInterviewGrouping.interviews(from: all))
        let sittingIds = Set(interviews.flatMap { $0.sittings.map(\.id) })
        for id in Set(transcriptTasks.keys).subtracting(sittingIds) {
            transcriptTasks.removeValue(forKey: id)?.cancel()
            messagesBySitting.removeValue(forKey: id)
        }
        for id in sittingIds.subtracting(transcriptTasks.keys) {
            let stream = chats.messages(chatId: id)
            transcriptTasks[id] = Task { [weak self] in
                for await messages in stream {
                    guard !Task.isCancelled, let self else { return }
                    self.messagesBySitting[id] = messages
                    self.rebuildPassages()
                }
            }
        }
        rebuildPassages()
    }

    func retryStory(interviewId: String) {
        guard failedStoryIDs.contains(interviewId) else { return }
        storyRevisions.removeValue(forKey: interviewId)
        reconcileCompletedStories()
    }

    private func forgetStory(_ id: String) {
        storyTasks.removeValue(forKey: id)?.cancel()
        storyRevisions.removeValue(forKey: id)
        completedStories.removeValue(forKey: id)
        failedStoryIDs.remove(id)
        generatingStoryIDs.remove(id)
    }

    private func reconcileCompletedStories() {
        guard let completedWriter else { return }
        let visible = interviews.filter { !deletingInterviewIds.contains($0.id) }
        let visibleIDs = Set(visible.map(\.id))
        for id in Set(storyRevisions.keys).subtracting(visibleIDs) {
            forgetStory(id)
            edition?.discardStory(id)
        }
        for interview in visible {
            let id = interview.id
            if let script, !interview.isComplete(in: script) {
                if storyRevisions[id] != nil { forgetStory(id) }
                continue
            }
            guard let revision = LifeStoryEdition.revision(of: interview, messages: messagesBySitting) else {
                if storyRevisions[id] != nil { forgetStory(id) }
                continue
            }
            guard storyRevisions[id] != revision else { continue }
            forgetStory(id)
            if let saved = edition?.savedStory(id, revision: revision) {
                completedStories[id] = saved
                storyRevisions[id] = revision
                continue
            }
            guard script != nil else { continue }
            storyRevisions[id] = revision
            generatingStoryIDs.insert(id)
            // Capture only this interview. A snapshot change cancels stale work.
            let source = messagesBySitting.filter { entry in interview.sittings.contains { $0.id == entry.key } }
            storyTasks[id] = Task { [weak self] in
                do {
                    try await Task.sleep(nanoseconds: 350_000_000)
                    let story = try await completedWriter(interview, source)
                    guard !Task.isCancelled, self?.storyRevisions[id] == revision else { return }
                    self?.completedStories[id] = story
                } catch {
                    guard !Task.isCancelled, self?.storyRevisions[id] == revision else { return }
                    self?.failedStoryIDs.insert(id)
                }
                self?.generatingStoryIDs.remove(id)
                self?.storyTasks.removeValue(forKey: id)
            }
        }
    }

    private func rebuildPassages() {
        reconcileCompletedStories()
        var next: [LifeStoryPassage] = []
        var loading = false
        for interview in interviews.reversed() where !deletingInterviewIds.contains(interview.id) {
            let keys = Set(interview.sittings.compactMap(\.interviewSection)).sorted()
            for key in keys where interview.progress(for: key) == .done {
                let sittings = interview.sittings(for: key)
                if sittings.contains(where: { messagesBySitting[$0.id] == nil }) { loading = true }
                // Older sessions stay readable when the script service is offline.
                let storedTitle = sittings.first?.title ?? ""
                let prefix = "Life story: "
                let fallback = storedTitle.hasPrefix(prefix) ? String(storedTitle.dropFirst(prefix.count)) : "Part \(key)"
                if let passage = LifeStoryPassage.make(
                    interview: interview, sectionKey: key, title: script?.section(key)?.title ?? fallback,
                    messagesBySitting: messagesBySitting
                ) {
                    next.append(passage)
                }
            }
        }
        isLoadingPassages = loading
        guard let edition else {
            if next != passages { passages = next }
            return
        }
        let revision = LifeStoryEdition.revision(next)
        if !loading, revision == editionRevision { return }
        editionTask?.cancel()
        editionRevision = loading ? nil : revision
        isEditingStory = false
        passages = next
        guard !loading, !next.isEmpty else { return }
        isEditingStory = true
        editionTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 500_000_000)
                let edited = try await edition.edit(next, revision: revision)
                guard !Task.isCancelled else { return }
                self?.passages = edited
            } catch {
                guard !Task.isCancelled else { return }
                // Source prose stays readable if the edition service is offline.
                self?.editionRevision = nil
            }
            self?.isEditingStory = false
        }
    }

    /// The interview with this id, or an empty one that has not been started yet.
    func interview(id: String) -> LifeInterview {
        interviews.first { $0.id == id }
            ?? LifeInterview(id: id, number: labels.next, sittings: [])
    }

    /// A fresh id for "Start a new interview". Nothing is stored until the first
    /// sitting begins.
    func newInterviewId() -> String {
        UUID().uuidString
    }

    /// Deletes every sitting of an interview, transcripts included.
    func delete(_ interview: LifeInterview) async -> Bool {
        deleteError = nil
        guard deletingInterviewIds.insert(interview.id).inserted else { return false }
        edition?.discard()
        edition?.discardStory(interview.id)
        rebuildPassages()
        defer {
            deletingInterviewIds.remove(interview.id)
            rebuildPassages()
        }
        var succeeded = true
        for sitting in interview.sittings {
            do {
                try await chats.deleteChat(id: sitting.id)
                messagesBySitting.removeValue(forKey: sitting.id)
            } catch {
                succeeded = false
                deleteError = "Some parts could not be deleted. Check your connection and try again."
                Self.logger.error("delete sitting failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        return succeeded
    }
}

enum LifeStoryError: LocalizedError {
    case unavailable

    var errorDescription: String? {
        "The Life Story Interview isn't available in this build."
    }
}
