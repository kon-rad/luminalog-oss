import XCTest
@testable import LuminaLog

@MainActor
private final class FakeReviewListing: GraphReviewListingAccess {
    var listing: GraphCandidateListing
    var pending: CheckedContinuation<GraphCandidateListing, Error>?
    var suspend = false
    var ready = true
    var active = false
    var changed: (@MainActor () -> Void)?
    var starts = 0
    var notifyOnStop = false
    init(_ listing: GraphCandidateListing) { self.listing = listing }
    func start(onInvalidated: @escaping @MainActor () -> Void) throws { starts += 1; active = true; changed = onInvalidated }
    func capture() async throws -> GraphCandidateListing {
        guard ready else { throw GraphCandidateError.unavailable }
        if suspend { return try await withCheckedThrowingContinuation { pending = $0 } }
        return listing
    }
    func publish(_ listing: GraphCandidateListing, apply: (GraphCandidateListing) throws -> Void) throws {
        guard active else { throw GraphCandidateError.unavailable }
        try apply(listing)
    }
    func stop() {
        active = false
        let callback = changed; changed = nil
        if notifyOnStop { callback?() }
    }
}

@MainActor
final class GraphReviewListModelTests: XCTestCase {
    private func listing(_ scope: KnowledgeGraphScope) -> GraphCandidateListing {
        .init(accountID: scope.accountID, keyGeneration: scope.keyGeneration, epoch: 1,
              locators: [.init(sourceID: "journal:one", sourceDigest: String(repeating: "a", count: 64), revision: 1, sourceGeneration: 1)])
    }

    func testAccountSwitchAndSameAccountKeyReplacementClearList() async {
        let scope = KnowledgeGraphScope(accountID: "alice", keyGeneration: UUID())
        var current: KnowledgeGraphScope? = scope
        let source = FakeReviewListing(listing(scope))
        let model = GraphReviewListModel(scope: scope, repository: source, currentScope: { current })
        await model.start()
        XCTAssertEqual(model.locators.count, 1)
        current = .init(accountID: "bob", keyGeneration: UUID())
        model.checkScope()
        XCTAssertFalse(model.available); XCTAssertTrue(model.locators.isEmpty); XCTAssertFalse(source.active)

        current = scope
        await model.start()
        XCTAssertTrue(model.available)
        current = .init(accountID: "alice", keyGeneration: UUID())
        model.checkScope()
        XCTAssertFalse(model.available); XCTAssertTrue(model.locators.isEmpty); XCTAssertFalse(source.active)
    }

    func testDisappearanceStopsAndRejectsStaleInFlightLoad() async {
        let scope = KnowledgeGraphScope(accountID: "alice", keyGeneration: UUID())
        let source = FakeReviewListing(listing(scope)); source.suspend = true
        let model = GraphReviewListModel(scope: scope, repository: source, currentScope: { scope })
        let loading = Task { await model.start() }
        while source.pending == nil { await Task.yield() }
        model.stop()
        source.pending?.resume(returning: source.listing)
        await loading.value
        XCTAssertFalse(model.available); XCTAssertTrue(model.locators.isEmpty); XCTAssertFalse(source.active)
    }

    func testOldFailureDoesNotClearNewerLoad() async {
        let scope = KnowledgeGraphScope(accountID: "alice", keyGeneration: UUID())
        let source = FakeReviewListing(listing(scope)); source.suspend = true
        let model = GraphReviewListModel(scope: scope, repository: source, currentScope: { scope })
        let old = Task { await model.start() }
        while source.pending == nil { await Task.yield() }
        model.stop(); source.suspend = false
        await model.start()
        XCTAssertTrue(model.available)
        source.pending?.resume(throwing: GraphCandidateError.staleSession)
        await old.value
        XCTAssertTrue(model.available); XCTAssertEqual(model.locators.count, 1)
    }

    func testListenerReadinessRetriesAfterInitialUnavailable() async {
        let scope = KnowledgeGraphScope(accountID: "alice", keyGeneration: UUID())
        let source = FakeReviewListing(listing(scope)); source.ready = false
        let model = GraphReviewListModel(scope: scope, repository: source, currentScope: { scope }, retryDelay: 0)
        await model.start()
        XCTAssertFalse(model.available)
        source.ready = true
        source.changed?()
        for _ in 0..<1_000 where !model.available { await Task.yield() }
        XCTAssertTrue(model.available)
        XCTAssertEqual(model.locators.count, 1)
        model.stop()
    }

    func testListenerInvalidationDuringLoadRetriesAndRejectsOldResult() async {
        let scope = KnowledgeGraphScope(accountID: "alice", keyGeneration: UUID())
        let source = FakeReviewListing(listing(scope)); source.suspend = true
        let model = GraphReviewListModel(scope: scope, repository: source, currentScope: { scope }, retryDelay: 0)
        let old = Task { await model.start() }
        while source.pending == nil { await Task.yield() }
        source.suspend = false
        source.changed?()
        for _ in 0..<1_000 where !model.available { await Task.yield() }
        XCTAssertTrue(model.available)
        source.pending?.resume(throwing: GraphCandidateError.staleSession)
        await old.value
        XCTAssertTrue(model.available)
        model.stop()
    }

    func testOverlappingLoadsDoNotLetOlderFailureClearNewerSuccess() async {
        let scope = KnowledgeGraphScope(accountID: "alice", keyGeneration: UUID())
        let source = FakeReviewListing(listing(scope)); source.suspend = true
        let model = GraphReviewListModel(scope: scope, repository: source, currentScope: { scope })
        let old = Task { await model.start() }
        while source.pending == nil { await Task.yield() }
        source.suspend = false
        await model.load(session: model.sessionToken)
        XCTAssertTrue(model.available)
        source.pending?.resume(throwing: GraphCandidateError.staleSession)
        await old.value
        XCTAssertTrue(model.available); XCTAssertEqual(model.locators.count, 1)
        model.stop()
    }

    func testQueuedRetryCannotRestartAfterStop() async {
        let scope = KnowledgeGraphScope(accountID: "alice", keyGeneration: UUID())
        let source = FakeReviewListing(listing(scope))
        let model = GraphReviewListModel(scope: scope, repository: source, currentScope: { scope })
        await model.start()
        model.retry()
        model.stop()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(source.starts, 1)
        XCTAssertFalse(source.active); XCTAssertFalse(model.available)
    }

    func testCancelledStartDoesNotRegisterListingObserver() async {
        let scope = KnowledgeGraphScope(accountID: "alice", keyGeneration: UUID())
        let source = FakeReviewListing(listing(scope))
        let model = GraphReviewListModel(scope: scope, repository: source, currentScope: { scope })
        let task = Task { await model.start() }
        task.cancel()
        await task.value
        XCTAssertEqual(source.starts, 0)
        XCTAssertFalse(source.active); XCTAssertFalse(model.available)
    }

    func testListenerChangeStopsObservationWhenScopeIsStale() async {
        let scope = KnowledgeGraphScope(accountID: "alice", keyGeneration: UUID())
        var current: KnowledgeGraphScope? = scope
        let source = FakeReviewListing(listing(scope)); source.notifyOnStop = true
        let model = GraphReviewListModel(scope: scope, repository: source, currentScope: { current }, retryDelay: 0)
        await model.start()
        current = .init(accountID: "bob", keyGeneration: UUID())
        source.changed?()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(source.active); XCTAssertFalse(model.available); XCTAssertTrue(model.locators.isEmpty)
        XCTAssertEqual(source.starts, 1)
    }

    func testAuthChangeDuringSuspendedInitialCaptureStopsAndRejectsResult() async {
        let scope = KnowledgeGraphScope(accountID: "alice", keyGeneration: UUID())
        var current: KnowledgeGraphScope? = scope
        let source = FakeReviewListing(listing(scope)); source.suspend = true
        let model = GraphReviewListModel(scope: scope, repository: source, currentScope: { current })
        let initial = Task { await model.start() }
        while source.pending == nil { await Task.yield() }
        // The independently running auth observer invokes this even while
        // the initial candidate read has not returned.
        current = .init(accountID: "bob", keyGeneration: UUID())
        model.checkScope()
        XCTAssertFalse(source.active)
        source.pending?.resume(returning: source.listing)
        await initial.value
        XCTAssertFalse(model.available); XCTAssertTrue(model.locators.isEmpty)
    }
}
