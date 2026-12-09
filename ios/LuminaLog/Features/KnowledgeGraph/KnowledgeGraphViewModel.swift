import Foundation
import UIKit

private enum KnowledgeGraphResponseError: Error { case invalid }

@MainActor
final class KnowledgeGraphViewModel: ObservableObject {
    enum Status: Equatable { case loading, indexing, ready, locked, failed }

    @Published private(set) var status: Status = .loading
    @Published private(set) var lastErrorDetail: String? = nil
    @Published private(set) var graph: KnowledgeGraphSnapshot?
    @Published private(set) var entities: [KnowledgeGraphEntity] = []
    @Published private(set) var nextCursor: String?
    @Published private(set) var selectedEvidence: [KnowledgeGraphEvidence] = []
    @Published private(set) var evidenceTitle: String?
    @Published private(set) var evidenceUnavailable = false
    @Published private(set) var isFocused = false
    @Published private(set) var isLoadingPage = false
    @Published private(set) var refreshID = UUID()
    @Published var searchText = ""
    @Published var filter = KnowledgeGraphFilter() {
        didSet {
            guard !suppressFilterInvalidation, oldValue != filter else { return }
            // SwiftUI debounces the next fetch; invalidate the old projection
            // and captured source actions immediately, not after that delay.
            clearData(preserveInput: true)
            status = .loading
        }
    }
    @Published private(set) var availableKinds: [String] = []

    private let repository: any KnowledgeGraphRepository
    private let currentScope: @MainActor () -> KnowledgeGraphScope?
    private var observation: (any KnowledgeGraphInvalidationObservation)?
    private var requestID = UUID()
    private var searchID = UUID()
    private var evidenceID = UUID()
    private var searchRevision: String?
    private var suppressFilterInvalidation = false
    private var lockObserver: NSObjectProtocol?

    init(repository: any KnowledgeGraphRepository,
         currentScope: @escaping @MainActor () -> KnowledgeGraphScope?) {
        self.repository = repository
        self.currentScope = currentScope
        startObserving()
        lockObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.clearForLock() }
        }
    }

    deinit { if let lockObserver { NotificationCenter.default.removeObserver(lockObserver) } }

    private func startObserving() {
        guard observation == nil else { return }
        observation = repository.observeInvalidation { [weak self] in self?.sourceChanged() }
    }

    /// An observed source or owner change revokes visible data before any new
    /// asynchronous work starts. Preserve only the owner's filter/search input.
    private func sourceChanged() {
        guard let scope = currentScope() else { clearForLock(); return }
        if let graph, graph.scope != scope { clearForLock(); return }
        clearData(preserveInput: true)
        status = .indexing
        refreshID = UUID()
    }

    func stop() {
        observation?.cancel(); observation = nil
        clearForLock()
    }

    func loadOverview() async {
        startObserving()
        guard let scope = currentScope() else { clearForLock(); return }
        let request = UUID(); requestID = request
        let requestedFilter = filter
        status = .loading
        graph = nil; entities = []; nextCursor = nil; searchRevision = nil
        evidenceID = UUID(); selectedEvidence = []; evidenceTitle = nil; evidenceUnavailable = false
        var applied = false
        do {
            try await repository.publishOverview(filter: requestedFilter, limit: 80) { result, kinds in
                guard !Task.isCancelled, self.requestID == request, self.currentScope() == scope,
                      result.scope == scope, kinds.scope == scope, requestedFilter == self.filter else { return }
                try self.validate(result, limit: 80)
                if self.clearUnsupportedEvidenceDates(result, requestedFilter: requestedFilter) { return }
                guard kinds.revision == result.revision else { throw KnowledgeGraphResponseError.invalid }
                self.availableKinds = kinds.values.sorted()
                self.graph = result
                self.isFocused = false
                self.selectedEvidence = []; self.evidenceTitle = nil
                self.status = .ready
                applied = true
            }
            if applied, requestID == request, status == .ready { await search(reset: true) }
        } catch KnowledgeGraphAvailabilityError.indexing {
            guard requestID == request, currentScope() == scope else { return }
            clearData(preserveInput: true); status = .indexing
        } catch KnowledgeGraphAvailabilityError.locked {
            guard requestID == request, currentScope() == scope else { return }
            clearForLock()
        } catch {
            guard !Task.isCancelled, requestID == request, currentScope() == scope else { return }
            lastErrorDetail = "\(type(of: error)): \(error.localizedDescription)"
            clearData(preserveInput: true); status = .failed
        }
    }

    func focus(_ entityID: String) async {
        guard let scope = currentScope(), status == .ready else { clearForLock(); return }
        let request = UUID(); requestID = request
        let requestedFilter = filter
        evidenceID = UUID(); selectedEvidence = []; evidenceTitle = nil; evidenceUnavailable = false
        do {
            try await repository.publishNeighborhood(entityID: entityID, filter: requestedFilter, limit: 40) { result in
                guard !Task.isCancelled, self.requestID == request, self.currentScope() == scope,
                      result.scope == scope, requestedFilter == self.filter else { return }
                try self.validate(result, limit: 40)
                if self.clearUnsupportedEvidenceDates(result, requestedFilter: requestedFilter) { return }
                self.graph = result; self.isFocused = true
                self.selectedEvidence = []; self.evidenceTitle = nil
            }
        } catch {
            guard !Task.isCancelled, requestID == request, currentScope() == scope else { return }
            lastErrorDetail = "\(type(of: error)): \(error.localizedDescription)"
            clearData(preserveInput: true); status = .failed
        }
    }

    func search(reset: Bool) async {
        guard let scope = currentScope(), status == .ready else { return }
        if !reset && (nextCursor == nil || isLoadingPage) { return }
        let query = searchText
        let requestedFilter = filter
        let cursor = reset ? nil : nextCursor
        let request = UUID(); searchID = request
        if reset { entities = []; nextCursor = nil; searchRevision = nil }
        isLoadingPage = true
        defer { if searchID == request { isLoadingPage = false } }
        var changedRevision = false
        do {
            try await repository.publishSearch(query: query, filter: requestedFilter, cursor: cursor, limit: 50) { result in
                guard !Task.isCancelled, self.searchID == request, self.currentScope() == scope,
                      result.scope == scope, query == self.searchText, requestedFilter == self.filter else { return }
                guard !result.revision.isEmpty, result.entities.count <= 50,
                      Set(result.entities.map(\.id)).count == result.entities.count else {
                    throw KnowledgeGraphResponseError.invalid
                }
                if !reset, let revision = self.searchRevision, revision != result.revision {
                    self.entities = []; self.nextCursor = nil; changedRevision = true
                    return
                }
                self.searchRevision = result.revision
                self.entities.append(contentsOf: result.entities)
                self.nextCursor = result.nextCursor
            }
            if changedRevision, searchID == request { await search(reset: true) }
        } catch {
            guard !Task.isCancelled, searchID == request, currentScope() == scope else { return }
            clearData(preserveInput: true); status = .failed
        }
    }

    func inspect(_ edgeID: String) async {
        guard let scope = currentScope(), let currentGraph = graph,
              let edge = currentGraph.edges.first(where: { $0.id == edgeID }) else { return }
        let request = UUID(); evidenceID = request
        let requestedFilter = filter
        selectedEvidence = []; evidenceTitle = nil; evidenceUnavailable = false
        do {
            try await repository.publishEvidence(edgeID: edgeID, filter: requestedFilter) { result in
                guard !Task.isCancelled, self.evidenceID == request, self.currentScope() == scope,
                      result.scope == scope, requestedFilter == self.filter,
                      self.graph?.revision == currentGraph.revision,
                      result.revision == currentGraph.revision else { return }
                self.selectedEvidence = result.items; self.evidenceTitle = edge.predicate
            }
        } catch {
            guard !Task.isCancelled, evidenceID == request, currentScope() == scope,
                  requestedFilter == filter else { return }
            selectedEvidence = []; evidenceTitle = nil; evidenceUnavailable = true
        }
    }

    /// A button event can arrive from a view drawn before an invalidation.
    /// Do not navigate with its captured evidence unless it is still in the
    /// current, account-scoped, published selection.
    func openEvidence(_ evidence: KnowledgeGraphEvidence,
                      perform: (KnowledgeGraphEvidence) -> Void) {
        guard status == .ready, let graph, currentScope() == graph.scope,
              evidenceTitle != nil, selectedEvidence.contains(evidence) else { return }
        perform(evidence)
    }

    func clearForLock() {
        clearData(preserveInput: false)
        status = .locked
    }

    func checkScope() {
        if let graph, currentScope() != graph.scope { clearForLock() }
    }

    private func validate(_ result: KnowledgeGraphSnapshot, limit: Int) throws {
        guard !result.revision.isEmpty, result.entities.count <= limit,
              result.totalEntities >= result.entities.count,
              (result.uncertainRelationshipCount ?? 0) >= 0,
              Set(result.entities.map(\.id)).count == result.entities.count,
              Set(result.edges.map(\.id)).count == result.edges.count else {
            throw KnowledgeGraphResponseError.invalid
        }
    }

    private func clearUnsupportedEvidenceDates(_ result: KnowledgeGraphSnapshot,
                                               requestedFilter: KnowledgeGraphFilter) -> Bool {
        guard !result.evidenceDateFilterAvailable,
              requestedFilter.from != nil || requestedFilter.until != nil else { return false }
        var updated = requestedFilter
        updated.from = nil; updated.until = nil
        graph = nil; entities = []; nextCursor = nil; status = .loading
        filter = updated
        return true
    }

    private func clearData(preserveInput: Bool) {
        requestID = UUID(); searchID = UUID(); evidenceID = UUID()
        graph = nil; entities = []; nextCursor = nil; selectedEvidence = []
        evidenceTitle = nil; evidenceUnavailable = false; isFocused = false; isLoadingPage = false
        searchRevision = nil; availableKinds = []
        if !preserveInput {
            searchText = ""
            suppressFilterInvalidation = true
            filter = KnowledgeGraphFilter()
            suppressFilterInvalidation = false
        }
    }
}
