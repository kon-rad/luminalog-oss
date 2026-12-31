import Foundation

/// Entry access is vault-only, including on first launch and during outages.
@MainActor
final class RoutedJournalRepository: JournalRepository {
    private let router: VaultBackendRouter

    init(router: VaultBackendRouter) { self.router = router }

    private func journals() async throws -> JournalRepository {
        try await router.journals()
    }

    func recentEntries(limit: Int) -> AsyncStream<[JournalEntry]> {
        router.stream(vault: { $0.journals.recentEntries(limit: limit) }, markdown: { $0.recentEntries(limit: limit) })
    }

    func entriesSince(_ date: Date) async throws -> [JournalEntry] {
        try await journals().entriesSince(date)
    }

    func entries(after: Date?, limit: Int) async throws -> [JournalEntry] {
        return try await journals().entries(after: after, limit: limit)
    }

    func entriesToday(timezone: TimeZone) -> AsyncStream<[JournalEntry]> {
        router.stream(vault: { $0.journals.entriesToday(timezone: timezone) }, markdown: { $0.entriesToday(timezone: timezone) })
    }

    func fetchAllEntries() async throws -> [JournalEntry] {
        return try await journals().fetchAllEntries()
    }

    func fetchAllEntriesWithSource() async throws -> (entries: [JournalEntry], isFromServer: Bool) {
        return try await journals().fetchAllEntriesWithSource()
    }

    func fetchEntries(ids: [String]) async throws -> [JournalEntry] {
        return try await journals().fetchEntries(ids: ids)
    }

    func entry(id: String) -> AsyncStream<JournalEntry?> {
        router.stream(vault: { $0.journals.entry(id: id) }, markdown: { $0.entry(id: id) })
    }

    func save(_ entry: JournalEntry) async throws {
        return try await journals().save(entry)
    }

    func updateAIFields(id: String, title: String?, summary: AIGeneration?, insights: AIGeneration?, prompts: AIPrompts?) async throws {
        return try await journals().updateAIFields(id: id, title: title, summary: summary, insights: insights, prompts: prompts)
    }

    func updateCognitiveMap(id: String, map: CognitiveMapGeneration) async throws {
        return try await journals().updateCognitiveMap(id: id, map: map)
    }

    func appendPhoto(id: String, item: MediaItem) async throws {
        try await journals().appendPhoto(id: id, item: item)
    }

    func updateContent(id: String, content: String, wordCount: Int, contentEditedAt: Date, appendedMedia: [MediaItem]) async throws {
        return try await journals().updateContent(
                id: id, content: content, wordCount: wordCount, contentEditedAt: contentEditedAt, appendedMedia: appendedMedia)
    }

    func applyEntryEdit(id: String, title: String, content: String, wordCount: Int, contentEditedAt: Date?, edit: EditRecord) async throws {
        return try await journals().applyEntryEdit(
                id: id, title: title, content: content, wordCount: wordCount, contentEditedAt: contentEditedAt, edit: edit)
    }

    func delete(id: String) async throws {
        return try await journals().delete(id: id)
    }

    func setExcludeFromShare(entryId: String, value: Bool) async throws {
        return try await journals().setExcludeFromShare(entryId: entryId, value: value)
    }

    func countEntries(on date: Date, excluding draftId: String) async throws -> Int {
        return try await journals().countEntries(on: date, excluding: draftId)
    }
}

@MainActor
final class RoutedChatRepository: ChatRepository {

    private let router: VaultBackendRouter

    init(router: VaultBackendRouter) {
        self.router = router
    }

    func window(_ scope: ChatWindow) -> AsyncStream<ChatPage> {
        router.stream(vault: { $0.chats.window(scope) }, markdown: { MarkdownChats($0).window(scope) })
    }

    func chats() -> AsyncStream<[Chat]> {
        router.stream(vault: { $0.chats.chats() }, markdown: { MarkdownChats($0).chats() })
    }

    func messages(chatId: String) -> AsyncStream<[ChatMessage]> {
        router.stream(vault: { $0.chats.messages(chatId: chatId) }, markdown: { MarkdownChats($0).messages(chatId: chatId) })
    }

    func createCompanionChat(kind: ChatKind, name: String, personaId: String, sharing: Bool, save: Bool, journalId: String?, journalTitle: String?) async throws -> Chat {
        let repository = try await router.chats()
        return try await repository.createCompanionChat(kind: kind, name: name, personaId: personaId, sharing: sharing, save: save, journalId: journalId, journalTitle: journalTitle)
    }

    func createChat(kind: ChatKind, title: String, journalId: String?, journalTitle: String?, mirrorId: String?) async throws -> Chat {
        let repository = try await router.chats()
        return try await repository.createChat(
                kind: kind, title: title, journalId: journalId, journalTitle: journalTitle, mirrorId: mirrorId)
    }

    func appendMessage(_ message: ChatMessage, to chatId: String) async throws {
        let repository = try await router.chats()
        return try await repository.appendMessage(message, to: chatId)
    }

    func updateChatTitle(id: String, title: String) async throws {
        let repository = try await router.chats()
        return try await repository.updateChatTitle(id: id, title: title)
    }

    func deleteChat(id: String) async throws {
        let repository = try await router.chats()
        return try await repository.deleteChat(id: id)
    }

    func createInterviewChat(title: String, interviewId: String, section: String, item: String) async throws -> Chat {
        let repository = try await router.chats()
        return try await repository.createInterviewChat(title: title, interviewId: interviewId, section: section, item: item)
    }

    func updateInterviewProgress(chatId: String, item: String?, sectionDone: Bool) async throws {
        let repository = try await router.chats()
        return try await repository.updateInterviewProgress(chatId: chatId, item: item, sectionDone: sectionDone)
    }

    func reserveRecordingKey(chatId: String, key: String) async throws {
        let repository = try await router.chats()
        return try await repository.reserveRecordingKey(chatId: chatId, key: key)
    }

    func updateRecording(chatId: String, recordingPath: String, durationSeconds: Double) async throws {
        let repository = try await router.chats()
        return try await repository.updateRecording(chatId: chatId, recordingPath: recordingPath, durationSeconds: durationSeconds)
    }

    func fetchAllChatsWithSource() async throws -> (chats: [Chat], isFromServer: Bool) {
        let repository = try await router.chats()
        return try await repository.fetchAllChatsWithSource()
    }

    /// Save the completed vault call with all turns and optional audio.
    func finishLiveCall(_ chat: Chat, recording: VoiceCallRecording?) async throws {
        let repository = try router.chatsNow()
        try await repository.finishLiveCall(chat, recording: recording)
    }

    /// Synchronous in the protocol. On the vault the turn is written to a file
    /// on this device before this returns, then staged; see `VaultChatRepository`.
    func stageVoiceTurn(_ message: ChatMessage, chatId: String) throws {
        let repository = try router.chatsNow()
        return try repository.stageVoiceTurn(message, chatId: chatId)
    }

    func fetchChat(id: String) async throws -> Chat? {
        let repository = try await router.chats()
        return try await repository.fetchChat(id: id)
    }

    func prepareHostedChat(chatId: String) async throws {
        let repository = try await router.chats()
        try await repository.prepareHostedChat(chatId: chatId)
    }

    func conversationHistory(chatId: String, interviewId: String?) async throws -> [ChatMessage] {
        let repository = try await router.chats()
        return try await repository.conversationHistory(chatId: chatId, interviewId: interviewId)
    }

    func fetchMessages(chatId: String) async throws -> [ChatMessage] {
        let repository = try await router.chats()
        return try await repository.fetchMessages(chatId: chatId)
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
        let vault = try await router.vault()
        return try await vault.profiles.update(profile)
    }

    func mergeOnboardingDraft(_ draft: [String: String], overwriteExisting: Bool) async throws {
        let vault = try await router.vault()
        return try await vault.profiles.mergeOnboardingDraft(draft, overwriteExisting: overwriteExisting)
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

    private let router: VaultBackendRouter

    init(router: VaultBackendRouter) {
        self.router = router
    }

    func report(for date: String) async throws -> DailyInsightsReport? {
        let vault = try await router.vault()
        return try await vault.dailyReports.report(for: date)
    }

    func recentReports(limit: Int, after lastId: String?) async throws -> [DailyInsightsReport] {
        let vault = try await router.vault()
        return try await vault.dailyReports.recentReports(limit: limit, after: lastId)
    }

    func save(_ report: DailyInsightsReport) async throws {
        let vault = try await router.vault()
        return try await vault.dailyReports.save(report)
    }

    func deleteReport(id: String) async throws {
        let vault = try await router.vault()
        return try await vault.dailyReports.deleteReport(id: id)
    }
}

@MainActor
final class RoutedEncouragementRepository: EncouragementRepository {

    private let router: VaultBackendRouter

    init(router: VaultBackendRouter) {
        self.router = router
    }

    func hasBatch(forDateKey dateKey: String) async throws -> Bool {
        let vault = try await router.vault()
        return try await vault.encouragements.hasBatch(forDateKey: dateKey)
    }

    func save(_ messages: [EncouragementMessage], inputs: MirrorInputs?) async throws {
        let vault = try await router.vault()
        return try await vault.encouragements.save(messages, inputs: inputs)
    }

    func message(id: String) async throws -> EncouragementMessage? {
        let vault = try await router.vault()
        return try await vault.encouragements.message(id: id)
    }

    func inputs(forDateKey dateKey: String) async throws -> MirrorInputs? {
        let vault = try await router.vault()
        return try await vault.encouragements.inputs(forDateKey: dateKey)
    }

    func messages(forDateKey dateKey: String) async throws -> [EncouragementMessage] {
        let vault = try await router.vault()
        return try await vault.encouragements.messages(forDateKey: dateKey)
    }

    func markDelivered(id: String, at date: Date) async throws {
        let vault = try await router.vault()
        return try await vault.encouragements.markDelivered(id: id, at: date)
    }

    func recentDelivered(limit: Int, before now: Date, after lastDeliveredAt: Date?) async throws -> [EncouragementMessage] {
        let vault = try await router.vault()
        return try await vault.encouragements.recentDelivered(limit: limit, before: now, after: lastDeliveredAt)
    }
}

@MainActor
final class RoutedUserFactRepository: UserFactRepository {

    private let router: VaultBackendRouter

    init(router: VaultBackendRouter) {
        self.router = router
    }

    func all() async throws -> [UserFact] {
        let vault = try await router.vault()
        return try await vault.userFacts.all()
    }

    func cached(accountID: String) async throws -> [UserFact] {
        let vault = try router.vaultNow()
        return try await vault.userFacts.cached(accountID: accountID)
    }

    func save(_ fact: UserFact) async throws {
        let vault = try await router.vault()
        return try await vault.userFacts.save(fact)
    }

    func delete(id: String) async throws {
        let vault = try await router.vault()
        return try await vault.userFacts.delete(id: id)
    }

    func deleteAll() async throws {
        let vault = try await router.vault()
        return try await vault.userFacts.deleteAll()
    }

    func state() async throws -> UserFactExtractionState {
        let vault = try await router.vault()
        return try await vault.userFacts.state()
    }

    func saveState(_ state: UserFactExtractionState) async throws {
        let vault = try await router.vault()
        return try await vault.userFacts.saveState(state)
    }

    func saveBatch(_ facts: [UserFact], progress: UserFactExtractionState?) async throws {
        let vault = try await router.vault()
        return try await vault.userFacts.saveBatch(facts, progress: progress)
    }

    func saveExtractionProgress(_ state: UserFactExtractionState) async throws {
        let vault = try await router.vault()
        return try await vault.userFacts.saveExtractionProgress(state)
    }
}
