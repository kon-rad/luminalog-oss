import XCTest
import UIKit
@testable import LuminaLog

@MainActor
private final class GraphScreenObservation: KnowledgeGraphInvalidationObservation {
    let onCancel: () -> Void
    init(onCancel: @escaping () -> Void) { self.onCancel = onCancel }
    func cancel() { onCancel() }
}

@MainActor
private final class GraphScreenRepository: KnowledgeGraphRepository {
    let scope: KnowledgeGraphScope
    var overviewHandler: (() async throws -> KnowledgeGraphSnapshot)?
    var beforeOverviewApply: (() async -> Void)?
    var pageRevision = "one"
    var evidenceDatesAvailable = false
    var evidenceCalls = 0
    var evidenceItems: [KnowledgeGraphEvidence] = []
    var overviewFilter: KnowledgeGraphFilter?
    var searchFilter: KnowledgeGraphFilter?
    var pageQueries: [String?] = []
    private var epoch = 0
    private var invalidated: (@MainActor () -> Void)?
    init(scope: KnowledgeGraphScope) { self.scope = scope }

    func observeInvalidation(_ handler: @escaping @MainActor () -> Void) -> any KnowledgeGraphInvalidationObservation {
        invalidated = handler
        return GraphScreenObservation { [weak self] in self?.invalidated = nil }
    }
    func invalidate() { epoch += 1; invalidated?() }
    func publishOverview(filter: KnowledgeGraphFilter, limit: Int,
                         apply: @MainActor (KnowledgeGraphSnapshot, KnowledgeGraphKinds) throws -> Void) async throws {
        let captured = epoch
        overviewFilter = filter
        let value: KnowledgeGraphSnapshot
        if let overviewHandler { value = try await overviewHandler() }
        else { value = KnowledgeGraphSnapshot(scope: scope, revision: "one", entities: [], edges: [], totalEntities: 0,
                                               evidenceDateFilterAvailable: evidenceDatesAvailable) }
        if let beforeOverviewApply { await beforeOverviewApply() }
        guard captured == epoch else { throw KnowledgeGraphAvailabilityError.indexing }
        try apply(value, KnowledgeGraphKinds(scope: scope, revision: "one", values: ["Person"]))
    }
    func publishSearch(query: String, filter: KnowledgeGraphFilter, cursor: String?, limit: Int,
                       apply: @MainActor (KnowledgeGraphEntityPage) throws -> Void) async throws {
        searchFilter = filter
        pageQueries.append(cursor)
        try apply(KnowledgeGraphEntityPage(scope: scope, revision: pageRevision,
            entities: [KnowledgeGraphEntity(id: cursor ?? "first", label: "Synthetic", kind: "Person")],
            nextCursor: cursor == nil ? "next" : nil))
    }
    func publishNeighborhood(entityID: String, filter: KnowledgeGraphFilter, limit: Int,
                             apply: @MainActor (KnowledgeGraphSnapshot) throws -> Void) async throws {
        try apply(KnowledgeGraphSnapshot(scope: scope, revision: "one", entities: [], edges: [], totalEntities: 0))
    }
    func publishEvidence(edgeID: String, filter: KnowledgeGraphFilter,
                         apply: @MainActor (KnowledgeGraphEvidenceResult) throws -> Void) async throws {
        guard filter.asOf == nil, filter.from == nil, filter.until == nil else {
            throw KnowledgeGraphAvailabilityError.unsupportedFilter
        }
        evidenceCalls += 1
        try apply(KnowledgeGraphEvidenceResult(scope: scope, revision: "one", items: evidenceItems))
    }
}

@MainActor
final class KnowledgeGraphViewModelTests: XCTestCase {
    func testLateOverviewCannotPublishAfterAccountChange() async {
        let alice = KnowledgeGraphScope(accountID: "alice", keyGeneration: UUID())
        let bob = KnowledgeGraphScope(accountID: "bob", keyGeneration: UUID())
        var current: KnowledgeGraphScope? = alice
        let repository = GraphScreenRepository(scope: alice)
        var pending: CheckedContinuation<KnowledgeGraphSnapshot, Error>?
        repository.overviewHandler = { try await withCheckedThrowingContinuation { pending = $0 } }
        let model = KnowledgeGraphViewModel(repository: repository, currentScope: { current })
        let task = Task { await model.loadOverview() }
        while pending == nil { await Task.yield() }
        current = bob
        pending?.resume(returning: KnowledgeGraphSnapshot(scope: alice, revision: "one",
            entities: [KnowledgeGraphEntity(id: "secret", label: "Private", kind: "Person")], edges: [], totalEntities: 1))
        await task.value
        XCTAssertNil(model.graph)
        XCTAssertTrue(model.entities.isEmpty)
    }

    func testLockClearsGraphAndSearchState() async {
        let scope = KnowledgeGraphScope(accountID: "alice", keyGeneration: UUID())
        let model = KnowledgeGraphViewModel(repository: GraphScreenRepository(scope: scope), currentScope: { scope })
        await model.loadOverview()
        XCTAssertNotNil(model.graph)
        XCTAssertFalse(model.entities.isEmpty)
        NotificationCenter.default.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        XCTAssertEqual(model.status, .locked)
        XCTAssertNil(model.graph)
        XCTAssertTrue(model.entities.isEmpty)
    }

    func testPaginationDoesNotCombineDifferentRevisions() async {
        let scope = KnowledgeGraphScope(accountID: "alice", keyGeneration: UUID())
        let repository = GraphScreenRepository(scope: scope)
        let model = KnowledgeGraphViewModel(repository: repository, currentScope: { scope })
        await model.loadOverview()
        repository.pageRevision = "two"
        await model.search(reset: false)
        XCTAssertEqual(model.entities.map(\.id), ["first"])
        XCTAssertEqual(repository.pageQueries.count, 3)
        XCTAssertNil(repository.pageQueries.last!)
    }

    func testOverviewAndSearchUseSameEvidenceDateAndKindFilter() async {
        let scope = KnowledgeGraphScope(accountID: "alice", keyGeneration: UUID())
        let repository = GraphScreenRepository(scope: scope)
        repository.evidenceDatesAvailable = true
        let model = KnowledgeGraphViewModel(repository: repository, currentScope: { scope })
        let filter = KnowledgeGraphFilter(kind: "Person", from: Date(timeIntervalSince1970: 100),
                                          until: Date(timeIntervalSince1970: 200))
        model.filter = filter
        await model.loadOverview()
        XCTAssertEqual(repository.overviewFilter, filter)
        XCTAssertEqual(repository.searchFilter, filter)
        XCTAssertEqual(model.availableKinds, ["Person"])
    }

    func testUnsupportedEvidenceDateConstraintNeverDisplaysAnUnfilteredSnapshot() async {
        let scope = KnowledgeGraphScope(accountID: "alice", keyGeneration: UUID())
        let repository = GraphScreenRepository(scope: scope)
        let model = KnowledgeGraphViewModel(repository: repository, currentScope: { scope })
        model.filter = KnowledgeGraphFilter(from: Date(timeIntervalSince1970: 100),
                                            until: Date(timeIntervalSince1970: 200))
        await model.loadOverview()
        XCTAssertNil(model.graph)
        XCTAssertEqual(model.status, .loading)
        XCTAssertNil(model.filter.from)
        XCTAssertNil(model.filter.until)
        XCTAssertTrue(repository.pageQueries.isEmpty)
        await model.loadOverview()
        XCTAssertNotNil(model.graph)
        XCTAssertEqual(model.status, .ready)
    }

    func testHistoricalGraphNeverFallsBackToCurrentEvidence() async {
        let scope = KnowledgeGraphScope(accountID: "alice", keyGeneration: UUID())
        let repository = GraphScreenRepository(scope: scope)
        let entities = [KnowledgeGraphEntity(id: "a", label: "A", kind: "Person"),
                        KnowledgeGraphEntity(id: "b", label: "B", kind: "Person")]
        repository.overviewHandler = {
            KnowledgeGraphSnapshot(scope: scope, revision: "one", entities: entities,
                edges: [KnowledgeGraphEdge(id: "edge", source: "a", target: "b", predicate: "met")], totalEntities: 2)
        }
        let model = KnowledgeGraphViewModel(repository: repository, currentScope: { scope })
        model.filter.asOf = Date(timeIntervalSince1970: 100)
        await model.loadOverview()
        await model.inspect("edge")
        XCTAssertEqual(repository.evidenceCalls, 0)
        XCTAssertTrue(model.evidenceUnavailable)
        XCTAssertNil(model.evidenceTitle)
    }

    func testSameRevisionButDifferentProjectionIsNotEqual() {
        let scope = KnowledgeGraphScope(accountID: "alice", keyGeneration: UUID())
        let a = KnowledgeGraphEntity(id: "a", label: "One", kind: "Person")
        let b = KnowledgeGraphEntity(id: "b", label: "Two", kind: "Person")
        let first = KnowledgeGraphSnapshot(scope: scope, revision: "one", entities: [a], edges: [], totalEntities: 1)
        let second = KnowledgeGraphSnapshot(scope: scope, revision: "one", entities: [b], edges: [], totalEntities: 1)
        XCTAssertNotEqual(first, second)
    }

    func testNegativeUncertaintyCountIsRejected() async {
        let scope = KnowledgeGraphScope(accountID: "alice", keyGeneration: UUID())
        let repository = GraphScreenRepository(scope: scope)
        repository.overviewHandler = {
            KnowledgeGraphSnapshot(scope: scope, revision: "one", entities: [], edges: [], totalEntities: 0,
                                   uncertainRelationshipCount: -1)
        }
        let model = KnowledgeGraphViewModel(repository: repository, currentScope: { scope })
        await model.loadOverview()
        XCTAssertEqual(model.status, .failed)
        XCTAssertNil(model.graph)
    }

    func testObservedChangeClearsVisibleGraphAndSchedulesReload() async {
        let scope = KnowledgeGraphScope(accountID: "alice", keyGeneration: UUID())
        let repository = GraphScreenRepository(scope: scope)
        let model = KnowledgeGraphViewModel(repository: repository, currentScope: { scope })
        await model.loadOverview()
        XCTAssertNotNil(model.graph)
        XCTAssertFalse(model.entities.isEmpty)
        model.searchText = "Maya"
        let previousRefresh = model.refreshID
        repository.invalidate()
        XCTAssertNil(model.graph)
        XCTAssertTrue(model.entities.isEmpty)
        XCTAssertEqual(model.status, .indexing)
        XCTAssertNotEqual(model.refreshID, previousRefresh)
        XCTAssertEqual(model.searchText, "Maya")
    }

    func testInvalidationBetweenReadAndApplyCannotPublishOldGraph() async {
        let scope = KnowledgeGraphScope(accountID: "alice", keyGeneration: UUID())
        let repository = GraphScreenRepository(scope: scope)
        repository.overviewHandler = {
            KnowledgeGraphSnapshot(scope: scope, revision: "one",
                entities: [.init(id: "a", label: "Old private data", kind: "Person")],
                edges: [], totalEntities: 1)
        }
        var pending: CheckedContinuation<Void, Never>?
        repository.beforeOverviewApply = { await withCheckedContinuation { pending = $0 } }
        let model = KnowledgeGraphViewModel(repository: repository, currentScope: { scope })
        let loading = Task { await model.loadOverview() }
        while pending == nil { await Task.yield() }
        repository.invalidate()
        pending?.resume()
        await loading.value
        XCTAssertNil(model.graph)
        XCTAssertTrue(model.entities.isEmpty)
        XCTAssertEqual(model.status, .indexing)
    }

    func testStaleEvidenceActionCannotNavigateAfterInvalidation() async {
        let scope = KnowledgeGraphScope(accountID: "alice", keyGeneration: UUID())
        let repository = GraphScreenRepository(scope: scope)
        repository.overviewHandler = {
            KnowledgeGraphSnapshot(scope: scope, revision: "one",
                entities: [.init(id: "a", label: "A", kind: "Person"), .init(id: "b", label: "B", kind: "Person")],
                edges: [.init(id: "edge", source: "a", target: "b", predicate: "met")], totalEntities: 2)
        }
        let evidence = KnowledgeGraphEvidence(id: "e", title: "Journal", excerpt: "Synthetic source",
                                               sourceKind: .journal, sourceID: "entry")
        repository.evidenceItems = [evidence]
        let model = KnowledgeGraphViewModel(repository: repository, currentScope: { scope })
        await model.loadOverview()
        await model.inspect("edge")
        var opens = 0
        model.openEvidence(evidence) { _ in opens += 1 }
        XCTAssertEqual(opens, 1)
        repository.invalidate()
        model.openEvidence(evidence) { _ in opens += 1 }
        XCTAssertEqual(opens, 1)
    }

    func testStopCancelsObserverAndReloadRegistersAgain() async {
        let scope = KnowledgeGraphScope(accountID: "alice", keyGeneration: UUID())
        let repository = GraphScreenRepository(scope: scope)
        let model = KnowledgeGraphViewModel(repository: repository, currentScope: { scope })
        await model.loadOverview()
        model.stop()
        repository.invalidate()
        XCTAssertEqual(model.status, .locked)
        await model.loadOverview()
        XCTAssertEqual(model.status, .ready)
        repository.invalidate()
        XCTAssertEqual(model.status, .indexing)
        XCTAssertNil(model.graph)
    }

    func testFilterChangeClearsGraphAndStaleEvidenceBeforeReload() async {
        let scope = KnowledgeGraphScope(accountID: "alice", keyGeneration: UUID())
        let repository = GraphScreenRepository(scope: scope)
        repository.overviewHandler = {
            KnowledgeGraphSnapshot(scope: scope, revision: "one",
                entities: [.init(id: "a", label: "A", kind: "person"), .init(id: "b", label: "B", kind: "person")],
                edges: [.init(id: "edge", source: "a", target: "b", predicate: "met")], totalEntities: 2)
        }
        let evidence = KnowledgeGraphEvidence(id: "e", title: "Journal", excerpt: "Synthetic source",
                                               sourceKind: .journal, sourceID: "entry")
        repository.evidenceItems = [evidence]
        let model = KnowledgeGraphViewModel(repository: repository, currentScope: { scope })
        await model.loadOverview()
        await model.inspect("edge")
        XCTAssertEqual(model.selectedEvidence, [evidence])
        model.filter.kind = "person"
        XCTAssertEqual(model.status, .loading)
        XCTAssertNil(model.graph)
        XCTAssertTrue(model.entities.isEmpty)
        XCTAssertTrue(model.selectedEvidence.isEmpty)
        var opened = false
        model.openEvidence(evidence) { _ in opened = true }
        XCTAssertFalse(opened)
    }
}
