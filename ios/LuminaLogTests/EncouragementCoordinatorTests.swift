import XCTest
import UserNotifications
@testable import LuminaLog

@MainActor
final class EncouragementCoordinatorTests: XCTestCase {

    // MARK: - Doubles

    /// Mirrors the AIService stub shape used by HomeViewModelTests: only the
    /// method under test carries behavior, everything else is inert.
    private final class StubAI: AIService {
        var callCount = 0
        var receivedPrevious: [String] = []
        var result = GeneratedMirrorEchoes(morning: "T-morning", afternoon: "T-afternoon", evening: "T-evening")
        var error: Error?

        func generateMirrorEchoes(previousMirrors: [String]) async throws -> GeneratedMirrorEchoes {
            callCount += 1
            await Task.yield()
            receivedPrevious = previousMirrors
            if let error { throw error }
            return result
        }

        func dailyPrompt() async throws -> [DailyPromptItem] { [] }
        func generateSummary(journalId: String) async throws -> AIGeneration {
            AIGeneration(text: "", model: "stub")
        }
        func streamChatReply(chatId: String, message: String) -> AsyncThrowingStream<String, Error> {
            AsyncThrowingStream { $0.finish() }
        }
        func requestIndex(journalId: String) async {}
        func deleteEntry(journalId: String) async throws {}
        func transcribeJournal(journalId: String) async throws {}
        func transcribeClip(audio: Data, contentType: String) async throws -> String { "" }
        func relatedEntries(journalId: String, limit: Int) async throws -> [RelatedEntry] { [] }
        func journalGraph() async throws -> JournalGraph { JournalGraph(nodes: [], links: []) }
        func generateDailyReport(date: String?, force: Bool) async throws -> DailyInsightsReport {
            throw URLError(.cancelled)
        }
    }

    private final class InMemoryRepo: EncouragementRepository {
        var stored: [EncouragementMessage] = []
        var batchDateKeys: Set<String> = []
        var deliveryWrites = 0
        var savedInputs: [MirrorInputs] = []

        func hasBatch(forDateKey dateKey: String) async throws -> Bool {
            batchDateKeys.contains(dateKey)
        }
        func save(_ messages: [EncouragementMessage], inputs: MirrorInputs?) async throws {
            stored.append(contentsOf: messages)
            if let inputs { savedInputs.append(inputs) }
            for m in messages { batchDateKeys.insert(EncouragementIds.dateKeyPrefix(m.id)) }
        }
        func message(id: String) async throws -> EncouragementMessage? {
            stored.first { $0.id == id }
        }
        func inputs(forDateKey dateKey: String) async throws -> MirrorInputs? {
            savedInputs.last { $0.dateKey == dateKey }
        }
        func messages(forDateKey dateKey: String) async throws -> [EncouragementMessage] {
            stored.filter { EncouragementIds.dateKeyPrefix($0.id) == dateKey }
        }
        func markDelivered(id: String, at date: Date) async throws {
            deliveryWrites += 1
            guard let i = stored.firstIndex(where: { $0.id == id }) else { return }
            stored[i].deliveredAt = date
        }
        func recentDelivered(limit: Int, before now: Date, after lastDeliveredAt: Date?) async throws -> [EncouragementMessage] {
            let delivered = stored
                .filter { guard let at = $0.deliveredAt else { return false }; return at <= now }
                .sorted { $0.deliveredAt! > $1.deliveredAt! }
            let remaining = lastDeliveredAt.map { cursor in delivered.drop { $0.deliveredAt! >= cursor } } ?? ArraySlice(delivered)
            return Array(remaining.prefix(limit))
        }
    }

    private final class SpyScheduler: ReminderScheduling {
        /// What `requestAuthorization()` returns, i.e. what the user answers
        /// the system prompt with. Only consulted when `status` is
        /// `.notDetermined`, matching the real `UNUserNotificationCenter`.
        var authorized = true
        /// What `authorizationStatus()` reports before any request this test
        /// makes. Defaults to already-authorized so the existing scheduling
        /// tests don't need to know about the permission dance.
        var status: UNAuthorizationStatus = .authorized
        private(set) var requestAuthorizationCallCount = 0
        var scheduled: [(id: String, title: String, body: String, date: Date?)] = []
        var userInfos: [String: [String: String]] = [:]
        var titles: [String: String] = [:]
        func requestAuthorization() async -> Bool {
            requestAuthorizationCallCount += 1
            if authorized { status = .authorized }
            return authorized
        }
        func authorizationStatus() async -> UNAuthorizationStatus { status }
        func reschedule(identifier: String, title: String, body: String, userInfo: [String: String], to fireDate: Date?) async {
            scheduled.append((identifier, title, body, fireDate))
            userInfos[identifier] = userInfo
            titles[identifier] = title
        }
    }

    // MARK: - Fixtures

    private func date(_ iso: String) -> Date {
        let f = ISO8601DateFormatter()
        f.timeZone = TimeZone(identifier: "UTC")
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: iso)!
    }

    private var defaults: UserDefaults!
    private let suiteName = "EncouragementCoordinatorTests"

    override func setUp() {
        super.setUp()
        UserDefaults().removePersistentDomain(forName: suiteName)
        defaults = UserDefaults(suiteName: suiteName)
        defaults.set(true, forKey: EncouragementPrefs.enabledKey) // Existing opt-in
    }

    override func tearDown() {
        UserDefaults().removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func makeCoordinator(
        ai: StubAI,
        repo: InMemoryRepo,
        scheduler: SpyScheduler,
        now: String = "2026-08-24T05:00:00Z"
    ) -> EncouragementCoordinator {
        EncouragementCoordinator(
            ai: ai, repository: repo, scheduler: scheduler,
            defaults: defaults, now: { self.date(now) }
        )
    }

    /// Profile pinned to UTC so slot times are predictable regardless of the
    /// simulator's timezone.
    private func utcProfile() -> UserProfile {
        var profile = UserProfile(id: "u1", displayName: "Kon")
        profile.timezone = "UTC"
        return profile
    }

    // MARK: - Tests

    func testConcurrentCyclesGenerateOneBatch() async {
        let ai = StubAI(), repo = InMemoryRepo(), scheduler = SpyScheduler()
        let runs = (0..<12).map { _ in
            let coordinator = makeCoordinator(ai: ai, repo: repo, scheduler: scheduler)
            return Task { @MainActor in await coordinator.runCycle(profile: self.utcProfile()) }
        }
        for run in runs { await run.value }
        await makeCoordinator(ai: ai, repo: repo, scheduler: scheduler).runCycle(profile: utcProfile())
        XCTAssertEqual(repo.deliveryWrites, 0)
        XCTAssertTrue(repo.stored.allSatisfy { $0.deliveredAt != nil })
        XCTAssertEqual(ai.callCount, 1)
        XCTAssertEqual(repo.stored.count, 3)
    }

    func testGeneratesSavesAndSchedulesThreeEchoes() async {
        let ai = StubAI(); let repo = InMemoryRepo(); let scheduler = SpyScheduler()
        let coordinator = makeCoordinator(ai: ai, repo: repo, scheduler: scheduler)

        await coordinator.runCycle(profile: utcProfile())

        XCTAssertEqual(ai.callCount, 1)
        XCTAssertEqual(repo.stored.count, 3)
        let armed = scheduler.scheduled.filter { $0.date != nil }
        XCTAssertEqual(armed.count, 3)
        // No title, so the whole collapsed notification height goes to the body.
        XCTAssertEqual(armed.map(\.title), ["", "", ""])
        XCTAssertEqual(armed.map(\.body), ["T-morning", "T-afternoon", "T-evening"])
        XCTAssertEqual(repo.stored.filter(\.isDelivered).count, 3)
    }

    func testPassesDeliveredHistoryToGeneration() async {
        let ai = StubAI(); let repo = InMemoryRepo(); let scheduler = SpyScheduler()
        repo.stored = [EncouragementMessage(
            id: "2026-08-23_morning", timeOfDay: .morning, text: "A past observation",
            createdAt: date("2026-08-23T05:00:00Z"), deliveredAt: date("2026-08-23T09:00:00Z")
        )]
        await makeCoordinator(ai: ai, repo: repo, scheduler: scheduler).runCycle(profile: utcProfile())
        XCTAssertEqual(ai.receivedPrevious, ["A past observation"])
    }

    func testGroundedEmptyBatchDoesNotRegenerateOnSameDay() async {
        let ai = StubAI()
        ai.result = GeneratedMirrorEchoes(
            morning: nil, afternoon: nil, evening: nil,
            sources: [MirrorSource(id: "e1", type: "text", title: "T", createdAt: date("2026-08-23T08:00:00Z"), content: "A real entry")]
        )
        let repo = InMemoryRepo(); let scheduler = SpyScheduler()
        let coordinator = makeCoordinator(ai: ai, repo: repo, scheduler: scheduler)
        await coordinator.runCycle(profile: utcProfile())
        await coordinator.runCycle(profile: utcProfile())
        XCTAssertEqual(ai.callCount, 1)
        XCTAssertTrue(repo.stored.isEmpty)
    }

    func testDoesNothingWhenTheFeatureIsDisabled() async {
        defaults.set(false, forKey: EncouragementPrefs.enabledKey)
        let ai = StubAI(); let repo = InMemoryRepo(); let scheduler = SpyScheduler()
        let coordinator = makeCoordinator(ai: ai, repo: repo, scheduler: scheduler)

        await coordinator.runCycle(profile: utcProfile())

        XCTAssertEqual(ai.callCount, 0)
        XCTAssertTrue(repo.stored.isEmpty)
        // Every slot is explicitly cancelled (scheduled with a nil date).
        XCTAssertEqual(scheduler.scheduled.filter { $0.date == nil }.count, EncouragementSlot.all.count)
    }

    func testSkipsTheAICallWhenTodaysBatchAlreadyExists() async {
        let ai = StubAI(); let repo = InMemoryRepo(); let scheduler = SpyScheduler()
        repo.batchDateKeys.insert("2026-08-24")
        repo.stored = [
            EncouragementMessage(id: "2026-08-24_morning", timeOfDay: .morning, text: "Old",
                                 createdAt: date("2026-08-24T05:00:00Z"), deliveredAt: nil),
        ]
        let coordinator = makeCoordinator(ai: ai, repo: repo, scheduler: scheduler)

        await coordinator.runCycle(profile: utcProfile())

        XCTAssertEqual(ai.callCount, 0)
        XCTAssertEqual(scheduler.scheduled.filter { $0.date != nil }.map(\.body), ["Old"])
    }

    func testSkipsASlotWhenTheModelHadNothingToGroundItIn() async {
        let ai = StubAI(); ai.result = GeneratedMirrorEchoes(morning: "T-morning", afternoon: nil, evening: "T-evening")
        let repo = InMemoryRepo(); let scheduler = SpyScheduler()
        let coordinator = makeCoordinator(ai: ai, repo: repo, scheduler: scheduler)

        await coordinator.runCycle(profile: utcProfile())

        XCTAssertEqual(repo.stored.count, 2)
        let armed = scheduler.scheduled.filter { $0.date != nil }
        XCTAssertEqual(armed.map(\.body), ["T-morning", "T-evening"])
        // The un-grounded afternoon slot is explicitly cancelled, not left dangling.
        XCTAssertEqual(scheduler.scheduled.filter { $0.date == nil }.map(\.id), [EncouragementSlot.all[1].id])
    }

    func testSchedulesOnlyRemainingSlotsOnAMidDayCatchUp() async {
        let ai = StubAI(); let repo = InMemoryRepo(); let scheduler = SpyScheduler()
        let coordinator = makeCoordinator(ai: ai, repo: repo, scheduler: scheduler, now: "2026-08-24T14:00:00Z")

        await coordinator.runCycle(profile: utcProfile())

        let armed = scheduler.scheduled.filter { $0.date != nil }
        XCTAssertEqual(armed.count, 1)
        XCTAssertEqual(armed[0].id, EncouragementSlot.all[2].id)
        XCTAssertEqual(armed[0].body, "T-evening")
        // The two already-past slots are cancelled, not silently left unarmed.
        XCTAssertEqual(scheduler.scheduled.filter { $0.date == nil }.count, 2)
    }

    func testDoesNotCallTheAIWhenNotificationPermissionIsDenied() async {
        let ai = StubAI(); let repo = InMemoryRepo(); let scheduler = SpyScheduler()
        scheduler.status = .denied
        let coordinator = makeCoordinator(ai: ai, repo: repo, scheduler: scheduler)

        await coordinator.runCycle(profile: utcProfile())

        XCTAssertEqual(ai.callCount, 0)
        XCTAssertTrue(repo.stored.isEmpty)
        // Already-denied is a terminal OS state; re-asking would be pointless.
        XCTAssertEqual(scheduler.requestAuthorizationCallCount, 0)
    }

    func testExplicitOptInRequestsPermissionAndGenerates() async {
        let ai = StubAI(); let repo = InMemoryRepo(); let scheduler = SpyScheduler()
        scheduler.status = .notDetermined
        scheduler.authorized = true
        let coordinator = makeCoordinator(ai: ai, repo: repo, scheduler: scheduler)

        defaults.removeObject(forKey: EncouragementPrefs.enabledKey)
        await coordinator.setEnabled(true, profile: utcProfile())
        XCTAssertEqual(coordinator.isEnabled, scheduler.authorized)

        XCTAssertEqual(scheduler.requestAuthorizationCallCount, 1)
        XCTAssertEqual(ai.callCount, 1)
        XCTAssertEqual(scheduler.scheduled.filter { $0.date != nil }.count, 3)
    }

    func testDoesNotCallTheAIWhenThePermissionRequestIsDenied() async {
        let ai = StubAI(); let repo = InMemoryRepo(); let scheduler = SpyScheduler()
        scheduler.status = .notDetermined
        scheduler.authorized = false
        let coordinator = makeCoordinator(ai: ai, repo: repo, scheduler: scheduler)

        defaults.removeObject(forKey: EncouragementPrefs.enabledKey)
        await coordinator.setEnabled(true, profile: utcProfile())
        XCTAssertEqual(coordinator.isEnabled, scheduler.authorized)

        XCTAssertEqual(scheduler.requestAuthorizationCallCount, 1)
        XCTAssertEqual(ai.callCount, 0)
        XCTAssertTrue(repo.stored.isEmpty)
    }

    func testStoresNothingWhenTheAIHasNothingToGroundAnySlotIn() async {
        let ai = StubAI(); ai.result = GeneratedMirrorEchoes(morning: nil, afternoon: nil, evening: nil)
        let repo = InMemoryRepo(); let scheduler = SpyScheduler()
        let coordinator = makeCoordinator(ai: ai, repo: repo, scheduler: scheduler)

        await coordinator.runCycle(profile: utcProfile())

        XCTAssertTrue(repo.stored.isEmpty)
        XCTAssertTrue(scheduler.scheduled.filter { $0.date != nil }.isEmpty)
    }

    func testStoresNothingWhenTheAICallFails() async {
        let ai = StubAI(); ai.error = URLError(.notConnectedToInternet)
        let repo = InMemoryRepo(); let scheduler = SpyScheduler()
        let coordinator = makeCoordinator(ai: ai, repo: repo, scheduler: scheduler)

        await coordinator.runCycle(profile: utcProfile())

        XCTAssertTrue(repo.stored.isEmpty)
        XCTAssertTrue(scheduler.scheduled.filter { $0.date != nil }.isEmpty)
    }

    func testDisablingCancelsEveryPendingSlot() async {
        let ai = StubAI(); let repo = InMemoryRepo(); let scheduler = SpyScheduler()
        let coordinator = makeCoordinator(ai: ai, repo: repo, scheduler: scheduler)

        await coordinator.runCycle(profile: utcProfile())
        scheduler.scheduled.removeAll()

        let enabled = await coordinator.setEnabled(false, profile: utcProfile())

        XCTAssertFalse(enabled)
        XCTAssertFalse(coordinator.isEnabled)
        XCTAssertEqual(scheduler.scheduled.filter { $0.date == nil }.count, EncouragementSlot.all.count)
    }

    func testSavesInputsWithTheBatch() async throws {
        let ai = StubAI(); let repo = InMemoryRepo(); let scheduler = SpyScheduler()
        ai.result = GeneratedMirrorEchoes(
            morning: "m", afternoon: "a", evening: "e",
            sources: [MirrorSource(id: "e1", type: "text", title: "T", createdAt: Date(), content: "c")],
            prompt: MirrorPrompt(system: "S", user: "U", model: "mod", attempts: 1, fallbackSlots: ["evening"]),
            carousel: MirrorCarousel(theme: "pause", story: "Private", photo: nil)
        )
        let coordinator = makeCoordinator(ai: ai, repo: repo, scheduler: scheduler)

        await coordinator.runCycle(profile: utcProfile())

        let inputs = try XCTUnwrap(repo.savedInputs.last)
        XCTAssertEqual(inputs.carousel, ai.result.carousel)
        XCTAssertEqual(inputs.system, "S")
        XCTAssertEqual(inputs.user, "U")
        XCTAssertEqual(inputs.fallbackSlots, [.evening])
        XCTAssertEqual(inputs.sources.map(\.id), ["e1"])
        XCTAssertEqual(inputs.dateKey, EncouragementIds.dateKeyPrefix(repo.stored[0].id))
    }

    func testOlderServerStillSavesSources() async throws {
        let ai = StubAI(); let repo = InMemoryRepo(); let scheduler = SpyScheduler()
        ai.result = GeneratedMirrorEchoes(
            morning: "m", afternoon: nil, evening: nil,
            sources: [MirrorSource(id: "e1", type: "text", title: "T", createdAt: Date(), content: "c")]
        )
        let coordinator = makeCoordinator(ai: ai, repo: repo, scheduler: scheduler)

        await coordinator.runCycle(profile: utcProfile())

        let inputs = try XCTUnwrap(repo.savedInputs.last)
        XCTAssertNil(inputs.system)
        XCTAssertEqual(inputs.sources.count, 1)
    }

    func testArmedNotificationsHaveNoTitleAndCarryTheMessageId() async throws {
        let ai = StubAI(); let repo = InMemoryRepo(); let scheduler = SpyScheduler()
        let coordinator = makeCoordinator(ai: ai, repo: repo, scheduler: scheduler)

        await coordinator.runCycle(profile: utcProfile())

        let armed = scheduler.scheduled.filter { $0.date != nil }
        XCTAssertFalse(armed.isEmpty, "the 05:00 UTC clock leaves every slot ahead")
        for slot in armed {
            XCTAssertEqual(scheduler.titles[slot.id], "")
            let id = try XCTUnwrap(scheduler.userInfos[slot.id]?[EncouragementPrefs.messageIdUserInfoKey])
            XCTAssertTrue(repo.stored.contains { $0.id == id })
        }
    }

    func testNoChoiceDoesNotPromptOrGenerateEvenWithWidgetOrReminderPermission() async {
        defaults.removeObject(forKey: EncouragementPrefs.enabledKey)
        let ai = StubAI(), repo = InMemoryRepo(), scheduler = SpyScheduler()
        let coordinator = makeCoordinator(ai: ai, repo: repo, scheduler: scheduler)
        XCTAssertFalse(coordinator.isEnabled)
        scheduler.status = .notDetermined
        await coordinator.runCycle(profile: utcProfile())
        scheduler.status = .authorized
        defaults.set(utcProfile().id, forKey: MirrorWidgetSync.preference)
        await coordinator.runCycle(profile: utcProfile())
        XCTAssertEqual(scheduler.requestAuthorizationCallCount, 0)
        XCTAssertEqual(ai.callCount, 0)
        XCTAssertTrue(repo.stored.isEmpty)
        XCTAssertFalse(scheduler.scheduled.contains { $0.date != nil })
    }

    func testWidgetNeedsExplicitMirrorOptInEvenWhenNotificationsDenied() async {
        defaults.removeObject(forKey: EncouragementPrefs.enabledKey)
        defaults.set(utcProfile().id, forKey: MirrorWidgetSync.preference)
        let ai = StubAI(), repo = InMemoryRepo(), scheduler = SpyScheduler()
        scheduler.status = .denied
        scheduler.authorized = false
        let coordinator = makeCoordinator(ai: ai, repo: repo, scheduler: scheduler)
        await coordinator.runCycle(profile: utcProfile())
        XCTAssertEqual(ai.callCount, 0)
        await coordinator.setEnabled(true, profile: utcProfile())
        XCTAssertTrue(coordinator.isEnabled)
        XCTAssertEqual(ai.callCount, 1)
        XCTAssertFalse(scheduler.scheduled.contains { $0.date != nil })
    }

    func testAutomaticRefreshNeverRequestsPermission() async {
        let ai = StubAI(), repo = InMemoryRepo(), scheduler = SpyScheduler()
        scheduler.status = .notDetermined
        let coordinator = makeCoordinator(ai: ai, repo: repo, scheduler: scheduler)
        await coordinator.runCycle(profile: utcProfile())
        XCTAssertEqual(scheduler.requestAuthorizationCallCount, 0)
        XCTAssertEqual(ai.callCount, 0)
    }

    func testDisabledPreferenceSurvivesRecreationAndKeepsHistory() async {
        let ai = StubAI(), repo = InMemoryRepo(), scheduler = SpyScheduler()
        let first = makeCoordinator(ai: ai, repo: repo, scheduler: scheduler)
        await first.runCycle(profile: utcProfile())
        XCTAssertEqual(ai.callCount, 1)
        await first.setEnabled(false, profile: utcProfile())
        let next = makeCoordinator(ai: ai, repo: repo, scheduler: scheduler, now: "2026-08-25T05:00:00Z")
        await next.runCycle(profile: utcProfile())
        XCTAssertFalse(next.isEnabled)
        XCTAssertEqual(ai.callCount, 1)
        XCTAssertEqual(repo.stored.count, 3)
    }
}
