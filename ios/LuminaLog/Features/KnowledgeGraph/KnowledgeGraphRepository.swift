import Foundation

/// A graph response is valid only for the account and unlocked-key generation
/// that produced it. Every graph and evidence read carries this scope.
struct KnowledgeGraphScope: Equatable, Sendable {
    let accountID: String
    let keyGeneration: UUID
}

/// Date bounds apply to the dates of supporting evidence. The upper bound is
/// exclusive, so a UI can express whole calendar days without time-zone loss.
struct KnowledgeGraphFilter: Equatable, Sendable {
    /// Nil means current; a date requests historical validity, not source age.
    var asOf: Date? = nil
    var kind: String? = nil
    var from: Date? = nil
    var until: Date? = nil
}

struct KnowledgeGraphKinds: Equatable, Sendable {
    let scope: KnowledgeGraphScope
    let revision: String
    let values: [String]
}

struct KnowledgeGraphEntity: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let label: String
    let kind: String
}

struct KnowledgeGraphEdge: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let source: String
    let target: String
    let predicate: String
}

struct KnowledgeGraphSnapshot: Equatable, Sendable {
    let scope: KnowledgeGraphScope
    /// A revision changes for every visible graph mutation, even at equal count.
    let revision: String
    let entities: [KnowledgeGraphEntity]
    let edges: [KnowledgeGraphEdge]
    let totalEntities: Int
    /// Relationships withheld because their requested temporal validity cannot
    /// be established. Nil means the scoped count has not been calculated.
    let uncertainRelationshipCount: Int?
    /// True only when the repository has verified source dates for this scoped
    /// snapshot and can apply evidence-date filters without substituting a
    /// fact's observation or creation date.
    let evidenceDateFilterAvailable: Bool

    init(scope: KnowledgeGraphScope, revision: String, entities: [KnowledgeGraphEntity],
         edges: [KnowledgeGraphEdge], totalEntities: Int,
         uncertainRelationshipCount: Int? = nil, evidenceDateFilterAvailable: Bool = false) {
        self.scope = scope
        self.revision = revision
        self.entities = entities
        self.edges = edges
        self.totalEntities = totalEntities
        self.uncertainRelationshipCount = uncertainRelationshipCount
        self.evidenceDateFilterAvailable = evidenceDateFilterAvailable
    }
}

struct KnowledgeGraphEntityPage: Equatable, Sendable {
    let scope: KnowledgeGraphScope
    let revision: String
    let entities: [KnowledgeGraphEntity]
    let nextCursor: String?
}

struct KnowledgeGraphEvidence: Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let excerpt: String
    let sourceKind: MemorySourceKind
    let sourceID: String
}

enum KnowledgeGraphAvailabilityError: Error {
    case indexing
    case locked
    case unsupportedFilter
}

struct KnowledgeGraphEvidenceResult: Equatable, Sendable {
    let scope: KnowledgeGraphScope
    let revision: String
    let items: [KnowledgeGraphEvidence]
}

@MainActor
protocol KnowledgeGraphInvalidationObservation: AnyObject {
    func cancel()
}

/// Implementations publish only while the same owner and source observation
/// epochs are held. Observed changes synchronously notify subscribers before
/// they can publish another result. Firebase's pre-listener window remains a
/// separate limitation of the underlying source architecture.
@MainActor
protocol KnowledgeGraphRepository: AnyObject {
    func observeInvalidation(_ handler: @escaping @MainActor () -> Void) -> any KnowledgeGraphInvalidationObservation
    func publishOverview(filter: KnowledgeGraphFilter, limit: Int,
                         apply: @MainActor (KnowledgeGraphSnapshot, KnowledgeGraphKinds) throws -> Void) async throws
    func publishSearch(query: String, filter: KnowledgeGraphFilter, cursor: String?, limit: Int,
                       apply: @MainActor (KnowledgeGraphEntityPage) throws -> Void) async throws
    func publishNeighborhood(entityID: String, filter: KnowledgeGraphFilter, limit: Int,
                             apply: @MainActor (KnowledgeGraphSnapshot) throws -> Void) async throws
    func publishEvidence(edgeID: String, filter: KnowledgeGraphFilter,
                         apply: @MainActor (KnowledgeGraphEvidenceResult) throws -> Void) async throws
    func conversationContext(for query: String?, asOf: Date, maxCharacters: Int) async -> String?
}

extension KnowledgeGraphRepository {
    func conversationContext(for query: String?, asOf: Date, maxCharacters: Int) async -> String? {
        nil
    }
}
