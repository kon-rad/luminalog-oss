import XCTest
@testable import LuminaLog

/// Counts every call a routed repository passes to the Firestore side.
@MainActor
final class FirestoreCallLog {
    private(set) var calls: [String] = []
    func hit(_ name: String) { calls.append(name) }
    func count(_ prefix: String) -> Int { calls.filter { $0.hasPrefix(prefix) }.count }
    func reset() { calls = [] }
}

/// Stands where `FirestoreJournalRepository` stands in the app, and records what reaches it.
@MainActor
final class CountingJournalRepository: JournalRepository {
    let inner: JournalRepository
    let log: FirestoreCallLog

    init(log: FirestoreCallLog) {
        self.inner = MockJournalRepository(entries: [])
        self.log = log
    }

    func recentEntries(limit: Int) -> AsyncStream<[JournalEntry]> { log.hit("journal.recentEntries"); return inner.recentEntries(limit: limit) }
    func entries(after: Date?, limit: Int) async throws -> [JournalEntry] { log.hit("journal.entries"); return try await inner.entries(after: after, limit: limit) }
    func entriesToday(timezone: TimeZone) -> AsyncStream<[JournalEntry]> { log.hit("journal.entriesToday"); return inner.entriesToday(timezone: timezone) }
    func fetchAllEntries() async throws -> [JournalEntry] { log.hit("journal.fetchAllEntries"); return try await inner.fetchAllEntries() }
    func fetchAllEntriesWithSource() async throws -> (entries: [JournalEntry], isFromServer: Bool) {
        log.hit("journal.fetchAllEntries")
        return try await inner.fetchAllEntriesWithSource()
    }
    func fetchEntries(ids: [String]) async throws -> [JournalEntry] { log.hit("journal.fetchEntries"); return try await inner.fetchEntries(ids: ids) }
    func entry(id: String) -> AsyncStream<JournalEntry?> { log.hit("journal.entry"); return inner.entry(id: id) }
    func save(_ entry: JournalEntry) async throws { log.hit("journal.save"); try await inner.save(entry) }
    func updateAIFields(id: String, title: String?, summary: AIGeneration?, insights: AIGeneration?, prompts: AIPrompts?) async throws {
        log.hit("journal.updateAIFields")
        try await inner.updateAIFields(id: id, title: title, summary: summary, insights: insights, prompts: prompts)
    }
    func updateCognitiveMap(id: String, map: CognitiveMapGeneration) async throws { log.hit("journal.updateCognitiveMap"); try await inner.updateCognitiveMap(id: id, map: map) }
    func updateContent(id: String, content: String, wordCount: Int, contentEditedAt: Date, appendedMedia: [MediaItem]) async throws {
        log.hit("journal.updateContent")
        try await inner.updateContent(id: id, content: content, wordCount: wordCount, contentEditedAt: contentEditedAt, appendedMedia: appendedMedia)
    }
    func applyEntryEdit(id: String, title: String, content: String, wordCount: Int, contentEditedAt: Date?, edit: EditRecord) async throws {
        log.hit("journal.applyEntryEdit")
        try await inner.applyEntryEdit(id: id, title: title, content: content, wordCount: wordCount, contentEditedAt: contentEditedAt, edit: edit)
    }
    func delete(id: String) async throws { log.hit("journal.delete"); try await inner.delete(id: id) }
    func setExcludeFromShare(entryId: String, value: Bool) async throws { log.hit("journal.setExcludeFromShare"); try await inner.setExcludeFromShare(entryId: entryId, value: value) }
    func countEntries(on date: Date, excluding draftId: String) async throws -> Int { log.hit("journal.countEntries"); return try await inner.countEntries(on: date, excluding: draftId) }
}

@MainActor
final class CountingChatRepository: ChatRepository {
    let inner: ChatRepository
    let log: FirestoreCallLog

    init(log: FirestoreCallLog) {
        self.inner = MockChatRepository(chats: [], messages: [:])
        self.log = log
    }

    func chats() -> AsyncStream<[Chat]> { log.hit("chat.chats"); return inner.chats() }
    func messages(chatId: String) -> AsyncStream<[ChatMessage]> { log.hit("chat.messages"); return inner.messages(chatId: chatId) }
    func createChat(kind: ChatKind, title: String, journalId: String?, journalTitle: String?, mirrorId: String?) async throws -> Chat {
        log.hit("chat.createChat")
        return try await inner.createChat(kind: kind, title: title, journalId: journalId, journalTitle: journalTitle, mirrorId: mirrorId)
    }
    func appendMessage(_ message: ChatMessage, to chatId: String) async throws { log.hit("chat.appendMessage"); try await inner.appendMessage(message, to: chatId) }
    func updateChatTitle(id: String, title: String) async throws { log.hit("chat.updateChatTitle"); try await inner.updateChatTitle(id: id, title: title) }
    func deleteChat(id: String) async throws { log.hit("chat.deleteChat"); try await inner.deleteChat(id: id) }
    func createInterviewChat(title: String, interviewId: String, section: String, item: String) async throws -> Chat {
        log.hit("chat.createInterviewChat")
        return try await inner.createInterviewChat(title: title, interviewId: interviewId, section: section, item: item)
    }
    func updateInterviewProgress(chatId: String, item: String?, sectionDone: Bool) async throws {
        log.hit("chat.updateInterviewProgress")
        try await inner.updateInterviewProgress(chatId: chatId, item: item, sectionDone: sectionDone)
    }
    func reserveRecordingKey(chatId: String, key: String) async throws { log.hit("chat.reserveRecordingKey"); try await inner.reserveRecordingKey(chatId: chatId, key: key) }
    func updateRecording(chatId: String, recordingPath: String, durationSeconds: Double) async throws {
        log.hit("chat.updateRecording")
        try await inner.updateRecording(chatId: chatId, recordingPath: recordingPath, durationSeconds: durationSeconds)
    }
    func fetchAllChatsWithSource() async throws -> (chats: [Chat], isFromServer: Bool) { log.hit("chat.fetchAllChats"); return try await inner.fetchAllChatsWithSource() }
    func stageVoiceTurn(_ message: ChatMessage, chatId: String) throws { log.hit("chat.stageVoiceTurn"); try inner.stageVoiceTurn(message, chatId: chatId) }
    func conversationHistory(chatId: String, interviewId: String?) async throws -> [ChatMessage] {
        log.hit("chat.conversationHistory")
        return try await inner.conversationHistory(chatId: chatId, interviewId: interviewId)
    }
    func fetchMessages(chatId: String) async throws -> [ChatMessage] { log.hit("chat.fetchMessages"); return try await inner.fetchMessages(chatId: chatId) }
}

@MainActor
final class CountingDailyReportRepository: DailyReportRepository {
    let inner = MockDailyReportRepository()
    let log: FirestoreCallLog
    init(log: FirestoreCallLog) { self.log = log }
    func report(for date: String) async throws -> DailyInsightsReport? { log.hit("report.report"); return try await inner.report(for: date) }
    func recentReports(limit: Int, after lastId: String?) async throws -> [DailyInsightsReport] { log.hit("report.recent"); return try await inner.recentReports(limit: limit, after: lastId) }
    func save(_ report: DailyInsightsReport) async throws { log.hit("report.save"); try await inner.save(report) }
    func deleteReport(id: String) async throws { log.hit("report.delete"); try await inner.deleteReport(id: id) }
}

@MainActor
final class CountingEncouragementRepository: EncouragementRepository {
    let inner = InMemoryEncouragementRepository()
    let log: FirestoreCallLog
    init(log: FirestoreCallLog) { self.log = log }
    func hasBatch(forDateKey dateKey: String) async throws -> Bool { log.hit("encouragement.hasBatch"); return try await inner.hasBatch(forDateKey: dateKey) }
    func save(_ messages: [EncouragementMessage], inputs: MirrorInputs?) async throws { log.hit("encouragement.save"); try await inner.save(messages, inputs: inputs) }
    func message(id: String) async throws -> EncouragementMessage? { log.hit("encouragement.message"); return try await inner.message(id: id) }
    func inputs(forDateKey dateKey: String) async throws -> MirrorInputs? { log.hit("encouragement.inputs"); return try await inner.inputs(forDateKey: dateKey) }
    func messages(forDateKey dateKey: String) async throws -> [EncouragementMessage] { log.hit("encouragement.messages"); return try await inner.messages(forDateKey: dateKey) }
    func markDelivered(id: String, at date: Date) async throws { log.hit("encouragement.markDelivered"); try await inner.markDelivered(id: id, at: date) }
    func recentDelivered(limit: Int, before now: Date, after lastDeliveredAt: Date?) async throws -> [EncouragementMessage] {
        log.hit("encouragement.recentDelivered")
        return try await inner.recentDelivered(limit: limit, before: now, after: lastDeliveredAt)
    }
}

@MainActor
final class CountingUserFactRepository: UserFactRepository {
    let inner = InMemoryUserFactRepository()
    let log: FirestoreCallLog
    init(log: FirestoreCallLog) { self.log = log }
    func all() async throws -> [UserFact] { log.hit("fact.all"); return try await inner.all() }
    func cached(accountID: String) async throws -> [UserFact] { log.hit("fact.cached"); return try await inner.cached(accountID: accountID) }
    func save(_ fact: UserFact) async throws { log.hit("fact.save"); try await inner.save(fact) }
    func delete(id: String) async throws { log.hit("fact.delete"); try await inner.delete(id: id) }
    func deleteAll() async throws { log.hit("fact.deleteAll"); try await inner.deleteAll() }
    func state() async throws -> UserFactExtractionState { log.hit("fact.state"); return try await inner.state() }
    func saveState(_ state: UserFactExtractionState) async throws { log.hit("fact.saveState"); try await inner.saveState(state) }
    func saveExtractionProgress(_ state: UserFactExtractionState) async throws { log.hit("fact.saveProgress"); try await inner.saveExtractionProgress(state) }
}

final class MemoryLastKnownStore: VaultLastKnownStore {
    var stored: [String: String] = [:]
    func backend(for uid: String) -> String? { stored[uid] }
    func setBackend(_ backend: String, for uid: String) { stored[uid] = backend }
}

/// Opens sessions over a `VaultSyncHarness` device instead of the network.
@MainActor
final class HarnessSessionFactory: VaultSessionFactory {
    let harness: VaultSyncHarness
    private(set) var opens = 0
    private(set) var lastDevice: VaultTestDevice?
    private(set) var uploadRefs: [String] = []
    private(set) var closed = 0
    let voiceTurnDirectory: URL

    init(_ harness: VaultSyncHarness) {
        self.harness = harness
        voiceTurnDirectory = harness.root.appendingPathComponent("voice-turns", isDirectory: true)
    }

    func open(uid: String, account: VaultAccount) async throws -> VaultOpenedSession {
        opens += 1
        let device = try await harness.device("phone", account: uid, storageGeneration: account.storageGeneration)
        lastDevice = device
        let session = await harness.session(device)
        return VaultOpenedSession(
            session: session, engine: device.engine, indexDirectory: nil, voiceTurnDirectory: voiceTurnDirectory,
            media: VaultMediaRoute(
                uid: uid,
                uploadURL: { [weak self] ref in
                    self?.uploadRefs.append(ref)
                    return URL(string: "https://storage.example/put/" + ref)!
                },
                downloadURL: { URL(string: "https://storage.example/get/" + $0)! },
                delete: { _ in }),
            close: { [weak self] in
                self?.closed += 1
                await session.dispose()
                await device.engine.dispose()
            })
    }
}

/// The app's repository wiring with test doubles on both sides.
@MainActor
final class WiringFixture {
    let harness: VaultSyncHarness
    let auth = MockAuthService(signedIn: true)
    let log = FirestoreCallLog()
    let lastKnown = MemoryLastKnownStore()
    let factory: HarnessSessionFactory
    let status = VaultSyncStatusModel()
    let profileBase = MockProfileRepository()
    let firestoreJournals: CountingJournalRepository
    let firestoreChats: CountingChatRepository
    let resolver: VaultBackendResolver
    let runtime: VaultRuntime
    let router: VaultBackendRouter
    let journals: RoutedJournalRepository
    let chats: RoutedChatRepository
    let profiles: RoutedProfileRepository
    let reports: RoutedDailyReportRepository
    let encouragements: RoutedEncouragementRepository
    let facts: RoutedUserFactRepository
    /// What the account route answers. Replace to simulate an outage.
    var answer: () async throws -> VaultAccount
    var clock = Date(timeIntervalSince1970: 1_765_800_000)

    var uid: String { MockData.userId }

    init(answer: (() async throws -> VaultAccount)? = nil) async throws {
        let harness = try await VaultSyncHarness(uid: MockData.userId)
        self.harness = harness
        factory = HarnessSessionFactory(harness)
        firestoreJournals = CountingJournalRepository(log: log)
        firestoreChats = CountingChatRepository(log: log)
        self.answer = answer ?? { VaultAccount(backend: "firestore", migrationState: "none") }
        let box = WeakBox<WiringFixture>()
        let auth = self.auth
        resolver = VaultBackendResolver(
            currentUid: { auth.currentUserId },
            fetchAccount: { _ in
                guard let fixture = box.value else { throw VaultCatalogError.network("gone") }
                return try await fixture.answer()
            },
            lastKnown: lastKnown, now: { box.value?.clock ?? Date() })
        runtime = VaultRuntime(factory: factory, profileBase: profileBase, status: status)
        router = VaultBackendRouter(resolver: resolver, runtime: runtime, currentUid: { auth.currentUserId })
        journals = RoutedJournalRepository(firestore: firestoreJournals, router: router)
        chats = RoutedChatRepository(firestore: firestoreChats, router: router)
        profiles = RoutedProfileRepository(firestore: profileBase, router: router)
        reports = RoutedDailyReportRepository(firestore: CountingDailyReportRepository(log: log), router: router)
        encouragements = RoutedEncouragementRepository(firestore: CountingEncouragementRepository(log: log), router: router)
        facts = RoutedUserFactRepository(firestore: CountingUserFactRepository(log: log), router: router)
        box.value = self
    }

    /// The account as the route describes a switched account.
    func vaultAccount(generation: Int = 1) -> VaultAccount {
        VaultAccount(
            backend: "vault", migrationState: "switched", storageGeneration: generation, storageKind: "argo_s3",
            vaultId: harness.vaultId, headRevision: 0, root: "users/\(uid)/")
    }

    /// An account already switched, known to this device.
    func switchToVault() {
        lastKnown.stored[uid] = "vault"
        let account = vaultAccount()
        answer = { account }
    }
}

@MainActor
final class WeakBox<T: AnyObject> {
    weak var value: T?
}

/// The first value of a stream, or nil when it ends or `seconds` pass first.
@MainActor
func firstValue<T>(_ stream: AsyncStream<T>, within seconds: TimeInterval = 5) async -> T? {
    let reader = Task { @MainActor () -> T? in
        for await value in stream { return value }
        return nil
    }
    let timeout = Task {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        reader.cancel()
    }
    let value = await reader.value
    timeout.cancel()
    return value
}

/// Wait until `condition` holds, up to `seconds`.
@MainActor
func eventually(_ seconds: TimeInterval = 5, _ condition: @MainActor () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return await condition()
}
