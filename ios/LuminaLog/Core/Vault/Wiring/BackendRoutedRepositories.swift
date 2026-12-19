import Foundation

// One routed repository per protocol. Each call asks the router where the
// signed-in account's journal is and passes the call on unchanged: to the
// existing Firestore repository, or to the vault repository of the account.
// The routed repositories sit under the indexing decorators, so search
// indexing works the same on both backends.

@MainActor
final class RoutedJournalRepository: JournalRepository {

    private let firestore: JournalRepository
    private let router: VaultBackendRouter

    init(firestore: JournalRepository, router: VaultBackendRouter) {
        self.firestore = firestore
        self.router = router
    }

    func recentEntries(limit: Int) -> AsyncStream<[JournalEntry]> {
        router.stream(firestore: { [firestore] in firestore.recentEntries(limit: limit) },
                      vault: { $0.journals.recentEntries(limit: limit) })
    }

    func entries(after: Date?, limit: Int) async throws -> [JournalEntry] {
        if let vault = try await router.vault() { return try await vault.journals.entries(after: after, limit: limit) }
        return try await firestore.entries(after: after, limit: limit)
    }

    func entriesToday(timezone: TimeZone) -> AsyncStream<[JournalEntry]> {
        router.stream(firestore: { [firestore] in firestore.entriesToday(timezone: timezone) },
                      vault: { $0.journals.entriesToday(timezone: timezone) })
    }

    func fetchAllEntries() async throws -> [JournalEntry] {
        if let vault = try await router.vault() { return try await vault.journals.fetchAllEntries() }
        return try await firestore.fetchAllEntries()
    }

    func fetchAllEntriesWithSource() async throws -> (entries: [JournalEntry], isFromServer: Bool) {
        if let vault = try await router.vault() { return try await vault.journals.fetchAllEntriesWithSource() }
        return try await firestore.fetchAllEntriesWithSource()
    }

    func fetchEntries(ids: [String]) async throws -> [JournalEntry] {
        if let vault = try await router.vault() { return try await vault.journals.fetchEntries(ids: ids) }
        return try await firestore.fetchEntries(ids: ids)
    }

    func entry(id: String) -> AsyncStream<JournalEntry?> {
        router.stream(firestore: { [firestore] in firestore.entry(id: id) }, vault: { $0.journals.entry(id: id) })
    }

    func save(_ entry: JournalEntry) async throws {
        if let vault = try await router.vault() { return try await vault.journals.save(entry) }
        try await firestore.save(entry)
    }

    func updateAIFields(id: String, title: String?, summary: AIGeneration?, insights: AIGeneration?, prompts: AIPrompts?) async throws {
        if let vault = try await router.vault() {
            return try await vault.journals.updateAIFields(id: id, title: title, summary: summary, insights: insights, prompts: prompts)
        }
        try await firestore.updateAIFields(id: id, title: title, summary: summary, insights: insights, prompts: prompts)
    }

    func updateCognitiveMap(id: String, map: CognitiveMapGeneration) async throws {
        if let vault = try await router.vault() { return try await vault.journals.updateCognitiveMap(id: id, map: map) }
        try await firestore.updateCognitiveMap(id: id, map: map)
    }

    func updateContent(id: String, content: String, wordCount: Int, contentEditedAt: Date, appendedMedia: [MediaItem]) async throws {
        if let vault = try await router.vault() {
            return try await vault.journals.updateContent(
                id: id, content: content, wordCount: wordCount, contentEditedAt: contentEditedAt, appendedMedia: appendedMedia)
        }
        try await firestore.updateContent(
            id: id, content: content, wordCount: wordCount, contentEditedAt: contentEditedAt, appendedMedia: appendedMedia)
    }

    func applyEntryEdit(id: String, title: String, content: String, wordCount: Int, contentEditedAt: Date?, edit: EditRecord) async throws {
        if let vault = try await router.vault() {
            return try await vault.journals.applyEntryEdit(
                id: id, title: title, content: content, wordCount: wordCount, contentEditedAt: contentEditedAt, edit: edit)
        }
        try await firestore.applyEntryEdit(
            id: id, title: title, content: content, wordCount: wordCount, contentEditedAt: contentEditedAt, edit: edit)
    }

    func delete(id: String) async throws {
        if let vault = try await router.vault() { return try await vault.journals.delete(id: id) }
        try await firestore.delete(id: id)
    }

    func setExcludeFromShare(entryId: String, value: Bool) async throws {
        if let vault = try await router.vault() { return try await vault.journals.setExcludeFromShare(entryId: entryId, value: value) }
        try await firestore.setExcludeFromShare(entryId: entryId, value: value)
    }

    func countEntries(on date: Date, excluding draftId: String) async throws -> Int {
        if let vault = try await router.vault() { return try await vault.journals.countEntries(on: date, excluding: draftId) }
        return try await firestore.countEntries(on: date, excluding: draftId)
    }
}

@MainActor
final class RoutedChatRepository: ChatRepository {

    private let firestore: ChatRepository
    private let router: VaultBackendRouter

    init(firestore: ChatRepository, router: VaultBackendRouter) {
        self.firestore = firestore
        self.router = router
    }

    func window(_ scope: ChatWindow) -> AsyncStream<ChatPage> {
        router.stream(firestore: { [firestore] in firestore.window(scope) }, vault: { $0.chats.window(scope) })
    }

    func chats() -> AsyncStream<[Chat]> {
        router.stream(firestore: { [firestore] in firestore.chats() }, vault: { $0.chats.chats() })
    }

    func messages(chatId: String) -> AsyncStream<[ChatMessage]> {
        router.stream(firestore: { [firestore] in firestore.messages(chatId: chatId) },
                      vault: { $0.chats.messages(chatId: chatId) })
    }

    func createChat(kind: ChatKind, title: String, journalId: String?, journalTitle: String?, mirrorId: String?) async throws -> Chat {
        if kind == .voice {
            guard let vault = try await router.vault() else { throw VaultCatalogError.unavailable(status: 503) }
            guard vault.chats.supportsCallSave else { throw VaultCatalogError.clientUpdateRequired(minFormatVersion: nil) }
            return try await vault.chats.createChat(
                kind: kind, title: title, journalId: journalId, journalTitle: journalTitle, mirrorId: mirrorId)
        }
        if let vault = try await router.vault() {
            return try await vault.chats.createChat(
                kind: kind, title: title, journalId: journalId, journalTitle: journalTitle, mirrorId: mirrorId)
        }
        return try await firestore.createChat(
            kind: kind, title: title, journalId: journalId, journalTitle: journalTitle, mirrorId: mirrorId)
    }

    func appendMessage(_ message: ChatMessage, to chatId: String) async throws {
        if let vault = try await router.vault() { return try await vault.chats.appendMessage(message, to: chatId) }
        try await firestore.appendMessage(message, to: chatId)
    }

    func updateChatTitle(id: String, title: String) async throws {
        if let vault = try await router.vault() { return try await vault.chats.updateChatTitle(id: id, title: title) }
        try await firestore.updateChatTitle(id: id, title: title)
    }

    func deleteChat(id: String) async throws {
        if let vault = try await router.vault() { return try await vault.chats.deleteChat(id: id) }
        try await firestore.deleteChat(id: id)
    }

    func createInterviewChat(title: String, interviewId: String, section: String, item: String) async throws -> Chat {
        guard let vault = try await router.vault() else { throw VaultCatalogError.unavailable(status: 503) }
        guard vault.chats.supportsCallSave else { throw VaultCatalogError.clientUpdateRequired(minFormatVersion: nil) }
        return try await vault.chats.createInterviewChat(title: title, interviewId: interviewId, section: section, item: item)
    }

    func updateInterviewProgress(chatId: String, item: String?, sectionDone: Bool) async throws {
        if let vault = try await router.vault() {
            return try await vault.chats.updateInterviewProgress(chatId: chatId, item: item, sectionDone: sectionDone)
        }
        try await firestore.updateInterviewProgress(chatId: chatId, item: item, sectionDone: sectionDone)
    }

    func reserveRecordingKey(chatId: String, key: String) async throws {
        if let vault = try await router.vault() { return try await vault.chats.reserveRecordingKey(chatId: chatId, key: key) }
        try await firestore.reserveRecordingKey(chatId: chatId, key: key)
    }

    func updateRecording(chatId: String, recordingPath: String, durationSeconds: Double) async throws {
        if let vault = try await router.vault() {
            return try await vault.chats.updateRecording(chatId: chatId, recordingPath: recordingPath, durationSeconds: durationSeconds)
        }
        try await firestore.updateRecording(chatId: chatId, recordingPath: recordingPath, durationSeconds: durationSeconds)
    }

    func fetchAllChatsWithSource() async throws -> (chats: [Chat], isFromServer: Bool) {
        if let vault = try await router.vault() { return try await vault.chats.fetchAllChatsWithSource() }
        return try await firestore.fetchAllChatsWithSource()
    }

    /// Save the completed vault call with all turns and optional audio.
    func finishLiveCall(_ chat: Chat, recording: VoiceCallRecording?) async throws {
        guard let vault = try router.vaultNow(), vault.uid == chat.userId else { throw VaultCatalogError.accountChanged }
        try await vault.chats.finishLiveCall(chat.id, recording: recording)
    }

    /// Synchronous in the protocol. On the vault the turn is written to a file
    /// on this device before this returns, then staged; see `VaultChatRepository`.
    func stageVoiceTurn(_ message: ChatMessage, chatId: String) throws {
        guard let vault = try router.vaultNow() else { throw VaultCatalogError.unavailable(status: 503) }
        try vault.chats.stageVoiceTurn(message, chatId: chatId)
    }

    func conversationHistory(chatId: String, interviewId: String?) async throws -> [ChatMessage] {
        if let vault = try await router.vault() {
            return try await vault.chats.conversationHistory(chatId: chatId, interviewId: interviewId)
        }
        return try await firestore.conversationHistory(chatId: chatId, interviewId: interviewId)
    }

    func fetchMessages(chatId: String) async throws -> [ChatMessage] {
        if let vault = try await router.vault() { return try await vault.chats.fetchMessages(chatId: chatId) }
        return try await firestore.fetchMessages(chatId: chatId)
    }
}

/// Identity, entitlement, consent and counters live in `users/{uid}` on both
/// backends, so those calls go straight to the Firestore repository and never
/// wait for the account route. Only the personal text is routed.
@MainActor
final class RoutedProfileRepository: ProfileRepository {

    private let firestore: VaultProfileRepository.Base
    private let router: VaultBackendRouter

    init(firestore: VaultProfileRepository.Base, router: VaultBackendRouter) {
        self.firestore = firestore
        self.router = router
    }

    func profile() -> AsyncStream<UserProfile?> {
        router.stream(
            firestore: { [firestore] in firestore.profile() },
            vault: { $0.profiles.profile() },
            unavailable: { [firestore] in
                // Identity and counters are still readable; the personal text is not.
                let source = firestore.profile()
                return AsyncStream { continuation in
                    let task = Task { @MainActor in
                        for await profile in source {
                            var shown = profile
                            shown?.biography = ""
                            shown?.details = UserProfile.ProfileDetails()
                            shown?.dailyPrompt = nil
                            continuation.yield(shown)
                        }
                        continuation.finish()
                    }
                    continuation.onTermination = { _ in task.cancel() }
                }
            })
    }

    func update(_ profile: UserProfile) async throws {
        if let vault = try await router.vault() { return try await vault.profiles.update(profile) }
        try await firestore.update(profile)
    }

    func mergeOnboardingDraft(_ draft: [String: String], overwriteExisting: Bool) async throws {
        if let vault = try await router.vault() {
            return try await vault.profiles.mergeOnboardingDraft(draft, overwriteExisting: overwriteExisting)
        }
        try await firestore.mergeOnboardingDraft(draft, overwriteExisting: overwriteExisting)
    }

    func ensureUserDocument(displayName: String?, email: String?, photoURL: URL?) async throws -> Bool {
        try await firestore.ensureUserDocument(displayName: displayName, email: email, photoURL: photoURL)
    }

    func addTotalWords(delta: Int) async throws { try await firestore.addTotalWords(delta: delta) }

    func reconcileDailyGoal(todayTotal: Int, now: Date) async throws {
        try await firestore.reconcileDailyGoal(todayTotal: todayTotal, now: now)
    }

    func recordMediaUploaded(kind: MediaKind, bytes: Int) async throws {
        try await firestore.recordMediaUploaded(kind: kind, bytes: bytes)
    }

    func recordTimeSpent(minutes: Int) async throws { try await firestore.recordTimeSpent(minutes: minutes) }

    func recordPromptAnswered() async throws { try await firestore.recordPromptAnswered() }

    func recordSoulConsent(_ granted: Bool) async throws { try await firestore.recordSoulConsent(granted) }
}

@MainActor
final class RoutedDailyReportRepository: DailyReportRepository {

    private let firestore: DailyReportRepository
    private let router: VaultBackendRouter

    init(firestore: DailyReportRepository, router: VaultBackendRouter) {
        self.firestore = firestore
        self.router = router
    }

    func report(for date: String) async throws -> DailyInsightsReport? {
        if let vault = try await router.vault() { return try await vault.dailyReports.report(for: date) }
        return try await firestore.report(for: date)
    }

    func recentReports(limit: Int, after lastId: String?) async throws -> [DailyInsightsReport] {
        if let vault = try await router.vault() { return try await vault.dailyReports.recentReports(limit: limit, after: lastId) }
        return try await firestore.recentReports(limit: limit, after: lastId)
    }

    func save(_ report: DailyInsightsReport) async throws {
        if let vault = try await router.vault() { return try await vault.dailyReports.save(report) }
        try await firestore.save(report)
    }

    func deleteReport(id: String) async throws {
        if let vault = try await router.vault() { return try await vault.dailyReports.deleteReport(id: id) }
        try await firestore.deleteReport(id: id)
    }
}

@MainActor
final class RoutedEncouragementRepository: EncouragementRepository {

    private let firestore: EncouragementRepository
    private let router: VaultBackendRouter

    init(firestore: EncouragementRepository, router: VaultBackendRouter) {
        self.firestore = firestore
        self.router = router
    }

    func hasBatch(forDateKey dateKey: String) async throws -> Bool {
        if let vault = try await router.vault() { return try await vault.encouragements.hasBatch(forDateKey: dateKey) }
        return try await firestore.hasBatch(forDateKey: dateKey)
    }

    func save(_ messages: [EncouragementMessage], inputs: MirrorInputs?) async throws {
        if let vault = try await router.vault() { return try await vault.encouragements.save(messages, inputs: inputs) }
        try await firestore.save(messages, inputs: inputs)
    }

    func message(id: String) async throws -> EncouragementMessage? {
        if let vault = try await router.vault() { return try await vault.encouragements.message(id: id) }
        return try await firestore.message(id: id)
    }

    func inputs(forDateKey dateKey: String) async throws -> MirrorInputs? {
        if let vault = try await router.vault() { return try await vault.encouragements.inputs(forDateKey: dateKey) }
        return try await firestore.inputs(forDateKey: dateKey)
    }

    func messages(forDateKey dateKey: String) async throws -> [EncouragementMessage] {
        if let vault = try await router.vault() { return try await vault.encouragements.messages(forDateKey: dateKey) }
        return try await firestore.messages(forDateKey: dateKey)
    }

    func markDelivered(id: String, at date: Date) async throws {
        if let vault = try await router.vault() { return try await vault.encouragements.markDelivered(id: id, at: date) }
        try await firestore.markDelivered(id: id, at: date)
    }

    func recentDelivered(limit: Int, before now: Date, after lastDeliveredAt: Date?) async throws -> [EncouragementMessage] {
        if let vault = try await router.vault() {
            return try await vault.encouragements.recentDelivered(limit: limit, before: now, after: lastDeliveredAt)
        }
        return try await firestore.recentDelivered(limit: limit, before: now, after: lastDeliveredAt)
    }
}

@MainActor
final class RoutedUserFactRepository: UserFactRepository {

    private let firestore: UserFactRepository
    private let router: VaultBackendRouter

    init(firestore: UserFactRepository, router: VaultBackendRouter) {
        self.firestore = firestore
        self.router = router
    }

    func all() async throws -> [UserFact] {
        if let vault = try await router.vault() { return try await vault.userFacts.all() }
        return try await firestore.all()
    }

    func cached(accountID: String) async throws -> [UserFact] {
        if let vault = try router.vaultNow() { return try await vault.userFacts.cached(accountID: accountID) }
        return try await firestore.cached(accountID: accountID)
    }

    func save(_ fact: UserFact) async throws {
        if let vault = try await router.vault() { return try await vault.userFacts.save(fact) }
        try await firestore.save(fact)
    }

    func delete(id: String) async throws {
        if let vault = try await router.vault() { return try await vault.userFacts.delete(id: id) }
        try await firestore.delete(id: id)
    }

    func deleteAll() async throws {
        if let vault = try await router.vault() { return try await vault.userFacts.deleteAll() }
        try await firestore.deleteAll()
    }

    func state() async throws -> UserFactExtractionState {
        if let vault = try await router.vault() { return try await vault.userFacts.state() }
        return try await firestore.state()
    }

    func saveState(_ state: UserFactExtractionState) async throws {
        if let vault = try await router.vault() { return try await vault.userFacts.saveState(state) }
        try await firestore.saveState(state)
    }

    func saveBatch(_ facts: [UserFact], progress: UserFactExtractionState?) async throws {
        if let vault = try await router.vault() { return try await vault.userFacts.saveBatch(facts, progress: progress) }
        try await firestore.saveBatch(facts, progress: progress)
    }

    func saveExtractionProgress(_ state: UserFactExtractionState) async throws {
        if let vault = try await router.vault() { return try await vault.userFacts.saveExtractionProgress(state) }
        try await firestore.saveExtractionProgress(state)
    }
}
