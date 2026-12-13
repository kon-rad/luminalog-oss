import XCTest
@testable import LuminaLog

@MainActor
final class UserFactsViewModelTests: XCTestCase {

    private typealias F = UserFactFixtures
    private let clock = UserFactFixtures.date("2026-09-28T12:00:00Z")
    private let utc = TimeZone(identifier: "UTC")!
    private var repo: InMemoryUserFactRepository!
    private var entries: [JournalEntry] = []
    private var reconcileCalls = 0
    private var reconcileWork: (@MainActor () async -> Int) = { 0 }
    private var pauseCalls = 0

    override func setUp() async throws {
        repo = InMemoryUserFactRepository()
        entries = [F.entry("e1", "2026-09-20T10:00:00Z"), F.entry("e2", "2026-09-21T10:00:00Z"), F.entry("e3", "2026-09-22T10:00:00Z")]
        reconcileCalls = 0
        reconcileWork = { 0 }
        pauseCalls = 0
    }

    private func make(consent: Bool = true, repository: UserFactRepository? = nil) -> UserFactsViewModel {
        UserFactsViewModel(
            repository: repository ?? repo,
            loadEntries: { [unowned self] in self.entries },
            hasConsent: { consent },
            reconcile: { [unowned self] in self.reconcileCalls += 1; return await self.reconcileWork() },
            pauseLearning: { [unowned self] in self.pauseCalls += 1 },
            now: { [unowned self] in self.clock },
            makeId: { "made" }
        )
    }

    func testLoadBuildsSectionsProposalsAndHistory() async throws {
        let proposal = UserFactProposal(kind: .update, statement: "New.", validTo: nil, reason: nil, evidence: ["e1"])
        for fact in [
            F.fact("p1", category: .person, lastConfirmed: "2026-09-01T10:00:00Z"),
            F.fact("p2", category: .person, lastConfirmed: "2026-09-10T10:00:00Z", proposal: proposal),
            F.fact("g1", category: .goal),
            F.fact("old", category: .place, status: .invalidated),
            F.fact("tomb", category: .identity, status: .rejected),
        ] { try await repo.save(fact) }
        let vm = make()
        await vm.load()
        XCTAssertEqual(vm.loadState, .loaded)
        XCTAssertEqual(vm.sections.map(\.category), [.person, .goal])
        XCTAssertEqual(vm.sections[0].facts.map(\.id), ["p2", "p1"])
        XCTAssertEqual(vm.proposals.map(\.id), ["p2"])
        XCTAssertEqual(vm.history.map(\.id), ["old"])
        XCTAssertFalse(vm.isEmpty)
    }

    func testTabFiltersAndPerEntryActiveItems() async throws {
        var f1 = F.fact("f1", category: .person, evidence: ["journal:e1"])
        f1.memoryKind = .semantic
        var m1 = F.fact("m1", category: .event, evidence: ["journal:e1"])
        m1.memoryKind = .episodic
        var f2 = F.fact("f2", category: .place, evidence: ["journal:e2"])
        f2.memoryKind = .semantic
        for fact in [f1, m1, f2] { try await repo.save(fact) }
        let vm = make()
        await vm.load()

        vm.filter = .facts
        XCTAssertEqual(vm.sections.flatMap(\.facts).map(\.id), ["f1", "f2"])
        vm.filter = .memories
        XCTAssertEqual(vm.sections.flatMap(\.facts).map(\.id), ["m1"])
        vm.filter = .category(.place)
        XCTAssertEqual(vm.sections.flatMap(\.facts).map(\.id), ["f2"])
        vm.filter = .all
        XCTAssertEqual(vm.sections.flatMap(\.facts).count, 3)

        XCTAssertEqual(vm.activeItems(forEntryId: "e1", kind: .semantic).map(\.id), ["f1"])
        XCTAssertEqual(vm.activeItems(forEntryId: "e1", kind: .episodic).map(\.id), ["m1"])
        XCTAssertTrue(vm.activeItems(forEntryId: "e2", kind: .episodic).isEmpty)
    }

    func testProgressCountsReadEntriesUntilAllAreRead() async throws {
        try await repo.saveState(UserFactExtractionState(processed: ["e1": 1]))
        let vm = make()
        await vm.load()
        XCTAssertEqual(vm.progress, .init(read: 1, total: 3))
        try await repo.saveState(UserFactExtractionState(processed: ["e1": 1, "e2": 1, "e3": 1]))
        await vm.load()
        XCTAssertEqual(vm.progress, .init(read: 3, total: 3), "the line stays visible when everything is read")
    }

    func testStartReconcilesAndReloadsWhenSomethingWasRead() async throws {
        reconcileWork = { [unowned self] in
            try? await self.repo.save(F.fact("fresh"))
            return 1
        }
        let vm = make()
        await vm.start()
        XCTAssertEqual(reconcileCalls, 1)
        XCTAssertEqual(vm.facts.map(\.id), ["fresh"])
    }

    func testStartDoesNotReconcileWithoutConsentOrWhenPaused() async throws {
        await make(consent: false).start()
        try await repo.saveState(UserFactExtractionState(learning: false))
        await make().start()
        XCTAssertEqual(reconcileCalls, 0)
    }

    func testAddCreatesAUserAuthoredFact() async throws {
        let vm = make()
        await vm.add(category: .goal, subject: " Marathon ", statement: " You are training for a marathon. ", validFrom: nil)
        let fact = try XCTUnwrap(repo.store["made"])
        XCTAssertEqual(fact.subject, "Marathon")
        XCTAssertEqual(fact.statement, "You are training for a marathon.")
        XCTAssertEqual(fact.origin, .user)
        XCTAssertTrue(fact.userAuthored)
        XCTAssertEqual(fact.evidence, [])
        XCTAssertEqual(vm.facts.map(\.id), ["made"])
    }

    func testEditMarksUserAuthoredAndClearsTheProposal() async throws {
        let proposal = UserFactProposal(kind: .update, statement: "X", validTo: nil, reason: nil, evidence: ["e1"])
        try await repo.save(F.fact("k", proposal: proposal))
        let vm = make()
        await vm.load()
        await vm.edit(vm.facts[0], category: .person, subject: "Maya", statement: "Maya is my twin.", validFrom: nil)
        let fact = try XCTUnwrap(repo.store["k"])
        XCTAssertEqual(fact.statement, "Maya is my twin.")
        XCTAssertTrue(fact.userAuthored)
        XCTAssertNil(fact.proposal)
        XCTAssertEqual(fact.origin, .extracted, "editing does not change where it came from")
    }

    func testMarkNotTrueClampsToValidFrom() async throws {
        try await repo.save(F.fact("k", validFrom: "2026-03-02T10:00:00Z"))
        let vm = make()
        await vm.load()
        await vm.markNotTrue(vm.facts[0], endedOn: F.date("2026-01-01T10:00:00Z"))
        let fact = try XCTUnwrap(repo.store["k"])
        XCTAssertEqual(fact.status, .invalidated)
        XCTAssertEqual(fact.validTo, F.date("2026-03-02T10:00:00Z"))
        XCTAssertTrue(fact.userAuthored)
    }

    func testRestoreMakesAnEndedFactTrueAgain() async throws {
        var ended = F.fact("k", status: .invalidated)
        ended.validTo = F.date("2026-06-01T10:00:00Z")
        ended.supersededBy = "other"
        try await repo.save(ended)
        let vm = make()
        await vm.load()
        await vm.restore(vm.facts[0])
        let fact = try XCTUnwrap(repo.store["k"])
        XCTAssertEqual(fact.status, .active)
        XCTAssertNil(fact.validTo)
        XCTAssertNil(fact.supersededBy)
        XCTAssertTrue(fact.userAuthored)
    }

    func testDeleteLeavesATombstoneThatNoListShows() async throws {
        try await repo.save(F.fact("k"))
        let vm = make()
        await vm.load()
        await vm.delete(vm.facts[0])
        XCTAssertEqual(repo.store["k"]?.status, .rejected)
        XCTAssertTrue(vm.sections.isEmpty)
        XCTAssertTrue(vm.history.isEmpty)
        XCTAssertTrue(vm.isEmpty)
    }

    func testAcceptingProposals() async throws {
        try await repo.save(F.fact("u", statement: "Old.", userAuthored: true,
                                   proposal: .init(kind: .update, statement: "New.", validTo: nil, reason: nil, evidence: ["e2"])))
        try await repo.save(F.fact("i", userAuthored: true,
                                   proposal: .init(kind: .invalidate, statement: nil, validTo: F.date("2026-09-21T10:00:00Z"),
                                                   reason: "You moved.", evidence: ["e2"])))
        let vm = make()
        await vm.load()
        let update = try XCTUnwrap(vm.fact(id: "u"))
        await vm.acceptProposal(update)
        let invalidate = try XCTUnwrap(vm.fact(id: "i"))
        await vm.acceptProposal(invalidate)
        XCTAssertEqual(repo.store["u"]?.statement, "New.")
        XCTAssertEqual(repo.store["u"]?.evidence, ["e0", "e2"])
        XCTAssertNil(repo.store["u"]?.proposal)
        XCTAssertEqual(repo.store["i"]?.status, .invalidated)
        XCTAssertEqual(repo.store["i"]?.validTo, F.date("2026-09-21T10:00:00Z"))
    }

    func testDismissingAProposalKeepsTheFact() async throws {
        try await repo.save(F.fact("u", statement: "Old.", userAuthored: true,
                                   proposal: .init(kind: .update, statement: "New.", validTo: nil, reason: nil, evidence: ["e2"])))
        let vm = make()
        await vm.load()
        await vm.dismissProposal(vm.facts[0])
        XCTAssertEqual(repo.store["u"]?.statement, "Old.")
        XCTAssertNil(repo.store["u"]?.proposal)
    }

    func testForgetEverythingDeletesAllAndStopsLearning() async throws {
        try await repo.save(F.fact("a"))
        try await repo.save(F.fact("tomb", status: .rejected))
        try await repo.saveState(UserFactExtractionState(processed: ["e1": 1]))
        let vm = make()
        await vm.load()
        await vm.forgetEverything()
        XCTAssertTrue(repo.store.isEmpty)
        let state = try await repo.state()
        XCTAssertFalse(state.learning)
        XCTAssertTrue(state.processed.isEmpty)
        XCTAssertFalse(vm.learning)
    }

    func testSetLearningPersists() async throws {
        let vm = make()
        await vm.setLearning(false)
        let state = try await repo.state()
        XCTAssertFalse(state.learning)
        XCTAssertFalse(vm.learning)
    }

    func testSourcesAreNewestFirstAndMarkDeletedEntries() async throws {
        try await repo.save(F.fact("k", evidence: ["e1", "gone", "e2"]))
        let vm = make()
        await vm.load()
        let sources = vm.sources(for: vm.facts[0])
        XCTAssertEqual(sources.map(\.id), ["journal:e2", "journal:gone", "journal:e1"])
        XCTAssertEqual(sources[0].title, "Title e2")
        XCTAssertFalse(sources[1].exists)
    }

    func testCaptionAndSpanFormatting() {
        let extracted = F.fact("k", lastConfirmed: "2026-09-12T10:00:00Z")
        XCTAssertEqual(UserFactFormat.caption(for: extracted, timeZone: utc), "Since Mar 2026 · last mentioned 12 Sep 2026")
        XCTAssertEqual(UserFactFormat.caption(for: F.fact("m", userAuthored: true), timeZone: utc), "Added by you")
        var edited = F.fact("e", userAuthored: false)
        edited.userAuthored = true
        XCTAssertEqual(UserFactFormat.caption(for: edited, timeZone: utc), "Edited by you")

        var ended = F.fact("x")
        ended.validTo = F.date("2026-06-15T10:00:00Z")
        XCTAssertEqual(UserFactFormat.span(for: ended, timeZone: utc), "Mar to Jun 2026")
        ended.validTo = F.date("2027-02-01T10:00:00Z")
        XCTAssertEqual(UserFactFormat.span(for: ended, timeZone: utc), "Mar 2026 to Feb 2027")
        ended.validFrom = nil
        XCTAssertEqual(UserFactFormat.span(for: ended, timeZone: utc), "Until Feb 2027")
    }

    /// Skipped entries count as done and the total is only what the reader can read
    /// (settled, not empty), so the progress line can finish.
    func testProgressCountsSkippedAsDoneAndOnlyEligibleEntries() async throws {
        entries += [F.entry("fresh", "2026-09-28T11:50:00Z"), F.entry("blank", "2026-09-20T10:00:00Z", content: "  ")]
        try await repo.saveState(UserFactExtractionState(processed: ["e1": 1], skipped: ["e2": 1]))
        let vm = make()
        await vm.load()
        XCTAssertEqual(vm.progress, .init(read: 2, total: 3))
        try await repo.saveState(UserFactExtractionState(processed: ["e1": 1, "e3": 1], skipped: ["e2": 1]))
        await vm.load()
        XCTAssertEqual(vm.progress, .init(read: 3, total: 3), "the unsettled and the blank entry are not counted")
    }

    /// The screen's `.task` fires again on every back navigation; only the first
    /// appearance reads. Pull to refresh (`start()`) always does.
    func testAppearStartsOnlyOnce() async {
        let vm = make()
        await vm.appear()
        await vm.appear()
        XCTAssertEqual(reconcileCalls, 1)
        await vm.start()
        XCTAssertEqual(reconcileCalls, 2)
    }

    func testForgetEverythingStopsLearningBeforeDeleting() async throws {
        try await repo.save(F.fact("a"))
        let hooked = HookedUserFactRepository(repo)
        var learningAtDelete: Bool?
        hooked.onDeleteAll = { [unowned self] in learningAtDelete = (try? await self.repo.state())?.learning }
        await make(repository: hooked).forgetEverything()
        XCTAssertEqual(learningAtDelete, false)
        XCTAssertTrue(repo.store.isEmpty)
    }

    func testForgetEverythingAndPausingBumpTheReconcilerPause() async {
        let vm = make()
        await vm.setLearning(true)
        XCTAssertEqual(pauseCalls, 0)
        await vm.setLearning(false)
        XCTAssertEqual(pauseCalls, 1)
        await vm.forgetEverything()
        XCTAssertEqual(pauseCalls, 2)
    }

    /// Another device with a slow clock can store a start later than now: the picker
    /// range must stay valid (lower <= upper) and the initial date inside it.
    func testNotTrueRangeClampsAStartLaterThanNow() {
        let now = F.date("2026-09-28T12:00:00Z")
        let future = F.date("2026-10-05T12:00:00Z")
        XCTAssertEqual(NotTrueAnymoreSheet.range(validFrom: future, now: now), now...now)
        XCTAssertEqual(NotTrueAnymoreSheet.range(validFrom: nil, now: now), Date.distantPast...now)
        let past = F.date("2026-03-02T10:00:00Z")
        XCTAssertEqual(NotTrueAnymoreSheet.range(validFrom: past, now: now), past...now)
        XCTAssertEqual(NotTrueAnymoreSheet.initialEnd(validFrom: future, now: now), now)
        XCTAssertEqual(NotTrueAnymoreSheet.initialEnd(validFrom: past, now: now), now)
    }
}
