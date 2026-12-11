import CryptoKit
import FirebaseFirestore
import Foundation
import UIKit

/// Search cursors are scoped to both data revision and the exact normalized
/// search/filter, so a page cannot be replayed into a different result set.
enum GraphSearchCursor {
    private struct Scope: Encodable {
        let revision: String
        let query: String
        let kind: String?
        let asOf: Date?
        let from: Date?
        let until: Date?
    }

    static func normalize(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    static func key(revision: String, query: String, filter: KnowledgeGraphFilter) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let scope = Scope(revision: revision, query: normalize(query), kind: filter.kind,
                          asOf: filter.asOf, from: filter.from, until: filter.until)
        return SHA256.hash(data: try encoder.encode(scope)).map { String(format: "%02x", $0) }.joined()
    }

    static func offset(_ cursor: String, key: String, count: Int) throws -> Int {
        let parts = cursor.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == Substring(key), let offset = Int(parts[1]),
              offset >= 0, offset <= count else { throw GraphOwnerRepositoryError.staleSnapshot }
        return offset
    }
}

struct GraphFullSourceBudget {
    private var digests: [String: String] = [:]
    private var used = 0
    mutating func include(_ source: GraphEvidenceSource) throws {
        if let digest = digests[source.sourceID] {
            guard digest == source.digest else { throw GraphOwnerRepositoryError.staleSnapshot }
        }
        // Each citation can hold a separately decoded body. Charge every copy,
        // even when its source ID and digest match an earlier citation.
        var bytes = 0
        for passage in source.passages {
            let (next, overflow) = bytes.addingReportingOverflow(passage.id.utf8.count + passage.text.utf8.count)
            guard !overflow else { throw GraphOwnerRepositoryError.snapshotTooLarge }
            bytes = next
        }
        let (total, overflow) = used.addingReportingOverflow(bytes)
        guard !overflow, total <= 8 * 1_024 * 1_024 else { throw GraphOwnerRepositoryError.snapshotTooLarge }
        used = total
        digests[source.sourceID] = source.digest
    }
}

/// Compares Firestore's exact nanoseconds to a Date boundary without rounding
/// the source timestamp into Date's lower precision. Ranges are half-open.
enum GraphRecordedDateOrdering {
    static func isBefore(_ timestamp: GraphEvidenceTimestamp, boundary: Date) throws -> Bool {
        guard (0..<1_000_000_000).contains(timestamp.nanoseconds) else { throw GraphEvidenceError.invalidEvidence }
        let interval = boundary.timeIntervalSinceReferenceDate
        guard interval.isFinite, let whole = Int64(exactly: interval.rounded(.down)) else {
            throw KnowledgeGraphAvailabilityError.unsupportedFilter
        }
        let (seconds, overflow) = whole.addingReportingOverflow(978_307_200)
        guard !overflow else { throw KnowledgeGraphAvailabilityError.unsupportedFilter }
        // Avoid both floating multiplication rounding and cancellation in
        // 1 - fraction for negative dates. Convert the exact binary fraction
        // to an integer nanosecond floor plus an exact remainder bit.
        let fraction = abs(interval - interval.rounded(.towardZero))
        let (floorNanos, remainder) = fractionalNanoseconds(fraction)
        let threshold: Int64
        if fraction == 0 {
            threshold = 0
        } else if interval < 0 {
            threshold = 1_000_000_000 - Int64(floorNanos)
        } else {
            threshold = Int64(floorNanos) + (remainder ? 1 : 0)
        }
        if timestamp.seconds != seconds { return timestamp.seconds < seconds }
        return Int64(timestamp.nanoseconds) < threshold
    }

    private static func fractionalNanoseconds(_ fraction: Double) -> (UInt64, Bool) {
        guard fraction > 0 else { return (0, false) }
        let bits = fraction.bitPattern
        let exponent = Int((bits >> 52) & 0x7ff)
        let significand = (bits & ((UInt64(1) << 52) - 1)) | (exponent == 0 ? 0 : UInt64(1) << 52)
        let shift = exponent == 0 ? 1_074 : 1_075 - exponent
        let product = significand.multipliedFullWidth(by: 1_000_000_000)
        if shift >= 128 { return (0, product.high != 0 || product.low != 0) }
        if shift >= 64 {
            let upperShift = shift - 64
            let quotient = product.high >> upperShift
            let discardedHigh = upperShift == 0 ? 0 : product.high & (UInt64.max >> (64 - upperShift))
            return (quotient, discardedHigh != 0 || product.low != 0)
        }
        let quotient = (product.high << (64 - shift)) | (product.low >> shift)
        let remainder = product.low & (UInt64.max >> (64 - shift))
        return (quotient, remainder != 0)
    }
}

enum GraphTemporalDeadline {
    static func delay(until boundary: Date, now: Date) -> TimeInterval {
        max(0, boundary.timeIntervalSince(now))
    }
}

enum GraphContextCitation {
    static func source(kind: MemorySourceKind, id: String) -> String {
        EvidenceRef(kind: kind, id: id).encoded
    }
}

enum GraphRequiredCitationPolicy {
    enum Decision: Equatable { case include, withheld, uncertain }

    static func decide(required: Int, valid: Int, invalid: Bool, uncertain: Bool) -> Decision {
        guard required > 0, !invalid else { return .withheld }
        if uncertain { return .uncertain }
        return valid == required ? .include : .withheld
    }
}

/// Grounded wiki input preserves the owner decision and the exact assertions
/// and citations validated against the current server-confirmed sources.
struct GraphWikiGrounding {
    struct Citation {
        let evidence: GraphOwnerEvidence
        let assertion: UserFact
        let source: GraphEvidenceSource?
    }
    struct Relationship {
        let decision: GraphOwnerRelationship
        let citations: [Citation]
    }
    let scope: KnowledgeGraphScope
    let revision: String
    let identities: [GraphOwnerIdentity]
    let relationships: [Relationship]
    let notes: [GraphOwnerEntry<GraphOwnerNote>]
    let memoryFacts: [UUID: [UserFact]]

    init(scope: KnowledgeGraphScope, revision: String, identities: [GraphOwnerIdentity],
         relationships: [Relationship], notes: [GraphOwnerEntry<GraphOwnerNote>],
         memoryFacts: [UUID: [UserFact]] = [:]) {
        self.scope = scope
        self.revision = revision
        self.identities = identities
        self.relationships = relationships
        self.notes = notes
        self.memoryFacts = memoryFacts
    }
}

/// A bounded graph/context result from one account and observation revision.
struct GraphConversationContext: Equatable, Sendable {
    let scope: KnowledgeGraphScope
    let revision: String
    let text: String
}

@MainActor
protocol GraphConversationContextReading: AnyObject {
    func publishContext(query: String, asOf: Date?, maxBytes: Int,
                        apply: @MainActor (GraphConversationContext?) throws -> Void) async throws
}

@MainActor
private final class GraphInvalidationHub {
    private var handlers: [UUID: @MainActor () -> Void] = [:]

    func add(_ handler: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID(); handlers[id] = handler; return id
    }
    func remove(_ id: UUID) { handlers[id] = nil }
    func notify() { for handler in Array(handlers.values) { handler() } }
}

@MainActor
private final class GraphInvalidationToken: KnowledgeGraphInvalidationObservation {
    private weak var hub: GraphInvalidationHub?
    private let id: UUID
    init(hub: GraphInvalidationHub, id: UUID) { self.hub = hub; self.id = id }
    func cancel() { hub?.remove(id) }
}

/// Owner decisions are necessary but not sufficient for graph publication:
/// every displayed relationship must also have a current, readable source and
/// a non-rejected, temporally eligible assertion. Callers must clear UI state
/// on `onInvalidated`, account switch and lock before requesting a fresh view.
/// This fences observed callbacks only, not Firebase's private pre-listener gap.
@MainActor
final class ScopedKnowledgeGraphRepository: KnowledgeGraphRepository, GraphConversationContextReading {
    private struct GroundedEdge {
        let edge: KnowledgeGraphEdge
        let citations: [KnowledgeGraphEvidence]
        let wikiRelationship: GraphWikiGrounding.Relationship?
    }
    private struct Projection {
        let scope: KnowledgeGraphScope
        let revision: String
        let entities: [GraphOwnerIdentity]
        let edges: [GroundedEdge]
        let memoryFacts: [UUID: [UserFact]]
        let uncertainCount: Int
        let evidenceDateFilterAvailable: Bool
        let allKinds: [String]
        let owner: GraphOwnerSnapshot
        let sourceObservation: (any GraphScopedSourceObserving)?
        let sourceEpoch: UInt64
        let capturedAt: Date
        let nextTemporalBoundary: Date?
    }

    private static func stripSources(_ result: Projection) -> Projection {
        let edges = result.edges.map { value in
            GroundedEdge(edge: value.edge, citations: value.citations,
                wikiRelationship: value.wikiRelationship.map { rel in
                    .init(decision: rel.decision,
                        citations: rel.citations.map {
                            .init(evidence: $0.evidence, assertion: $0.assertion, source: nil)
                        })
                })
        }
        return Projection(scope: result.scope, revision: result.revision, entities: result.entities,
            edges: edges, memoryFacts: result.memoryFacts, uncertainCount: result.uncertainCount,
            evidenceDateFilterAvailable: result.evidenceDateFilterAvailable, allKinds: result.allKinds,
            owner: result.owner, sourceObservation: result.sourceObservation, sourceEpoch: result.sourceEpoch,
            capturedAt: result.capturedAt, nextTemporalBoundary: result.nextTemporalBoundary)
    }

    private let ownerAccess: any GraphScopedOwnerAccess
    private let resolver: any GraphScopedEvidenceResolving
    private let sourceFactory: GraphScopedSourceFactory
    private let loadUserFacts: (@MainActor () async -> [UserFact])?
    private let invalidations: GraphInvalidationHub
    private var sourceObservation: (any GraphScopedSourceObserving)?
    private var sourceSignature: String?
    private let now: () -> Date
    private var stopped = false
    private var wikiProjection: Projection?
    private var temporalTimer: Timer?
    private var scheduledTemporalBoundary: Date?
    private var clockObservers: [NSObjectProtocol] = []

    convenience init(ownerRepository: GraphOwnerRepository, resolver: GraphAssertionEvidenceResolver,
                     firestore: Firestore = .firestore(), now: @escaping () -> Date = Date.init,
                     loadUserFacts: (@MainActor () async -> [UserFact])? = nil) throws {
        // Both Firestore instances must deliver callbacks on main so UI clear
        // is synchronous after the lock-protected observation is invalidated.
        guard firestore.settings.dispatchQueue === DispatchQueue.main, ownerRepository.callbacksOnMainQueue else {
            throw KnowledgeGraphAvailabilityError.indexing
        }
        try self.init(ownerAccess: LiveGraphScopedOwnerAccess(repository: ownerRepository), resolver: resolver,
            sourceFactory: { accountID, evidence, invalidated in
                try GraphSourceObservation(firestore: firestore, accountID: accountID,
                                           evidence: evidence, onInvalidated: invalidated)
            }, now: now, loadUserFacts: loadUserFacts)
    }

    init(ownerAccess: any GraphScopedOwnerAccess, resolver: any GraphScopedEvidenceResolving,
         sourceFactory: @escaping GraphScopedSourceFactory, now: @escaping () -> Date = Date.init,
         loadUserFacts: (@MainActor () async -> [UserFact])? = nil) throws {
        self.ownerAccess = ownerAccess
        self.resolver = resolver
        self.sourceFactory = sourceFactory
        self.now = now
        self.loadUserFacts = loadUserFacts
        let invalidations = GraphInvalidationHub()
        self.invalidations = invalidations
        try ownerAccess.startObserving { [weak self] in
            MainActor.assumeIsolated { self?.invalidate() }
        }
        for name in [UIApplication.significantTimeChangeNotification, UIApplication.willEnterForegroundNotification] {
            clockObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.invalidate() }
            })
        }
    }

    #if DEBUG
    private var beforeNextPublish: (@MainActor () -> Void)?
    func testBeforeNextPublish(_ action: @escaping @MainActor () -> Void) { beforeNextPublish = action }
    var testHasWikiProjection: Bool { wikiProjection != nil }
    var testCachedWikiHasFullSourceBodies: Bool {
        wikiProjection?.edges.contains { $0.wikiRelationship?.citations.contains { $0.source != nil } ?? false } ?? false
    }
    #endif

    func observeInvalidation(_ handler: @escaping @MainActor () -> Void) -> any KnowledgeGraphInvalidationObservation {
        GraphInvalidationToken(hub: invalidations, id: invalidations.add(handler))
    }

    private func invalidate() {
        wikiProjection = nil
        invalidations.notify()
    }

    /// Revoke all publication gates before releasing a session-scoped reader.
    func stop() {
        guard !stopped else { return }
        stopped = true
        temporalTimer?.invalidate()
        temporalTimer = nil
        for observer in clockObservers { NotificationCenter.default.removeObserver(observer) }
        clockObservers.removeAll()
        wikiProjection = nil
        sourceObservation?.close()
        sourceObservation = nil
        sourceSignature = nil
        ownerAccess.close()
        invalidations.notify()
    }

    func publishOverview(filter: KnowledgeGraphFilter, limit: Int,
                         apply: @MainActor (KnowledgeGraphSnapshot, KnowledgeGraphKinds) throws -> Void) async throws {
        guard (1...80).contains(limit) else { throw GraphOwnerRepositoryError.invalidRecord }
        let result = try await projection(filter: filter)
        let selected = Array(result.entities.prefix(limit))
        let ids = Set(selected.map { Self.id($0.id) })
        let snapshot = KnowledgeGraphSnapshot(scope: result.scope, revision: result.revision,
            entities: selected.map(Self.entity), edges: result.edges.map(\.edge).filter { ids.contains($0.source) && ids.contains($0.target) },
            totalEntities: result.entities.count, uncertainRelationshipCount: result.uncertainCount, evidenceDateFilterAvailable: result.evidenceDateFilterAvailable)
        let kinds = KnowledgeGraphKinds(scope: result.scope, revision: result.revision, values: result.allKinds)
        try publish(result) { try apply(snapshot, kinds) }
    }

    func publishSearch(query: String, filter: KnowledgeGraphFilter, cursor: String?, limit: Int,
                       apply: @MainActor (KnowledgeGraphEntityPage) throws -> Void) async throws {
        guard (1...100).contains(limit), query.utf8.count <= 1_200 else { throw GraphOwnerRepositoryError.invalidRecord }
        let result = try await projection(filter: filter)
        let needle = GraphSearchCursor.normalize(query)
        let cursorKey = try GraphSearchCursor.key(revision: result.revision, query: query, filter: filter)
        let values = result.entities.filter { identity in
            needle.isEmpty || ([identity.name] + identity.aliases).contains { GraphSearchCursor.normalize($0).contains(needle) }
        }
        let start = try cursor.map { try GraphSearchCursor.offset($0, key: cursorKey, count: values.count) } ?? 0
        let end = min(values.count, start + limit)
        let page = KnowledgeGraphEntityPage(scope: result.scope, revision: result.revision,
            entities: values[start..<end].map(Self.entity), nextCursor: end < values.count ? "\(cursorKey):\(end)" : nil)
        try publish(result) { try apply(page) }
    }

    func publishNeighborhood(entityID: String, filter: KnowledgeGraphFilter, limit: Int,
                             apply: @MainActor (KnowledgeGraphSnapshot) throws -> Void) async throws {
        guard (1...40).contains(limit) else { throw GraphOwnerRepositoryError.invalidRecord }
        let result = try await projection(filter: filter)
        guard let focused = result.entities.first(where: { Self.id($0.id) == entityID }) else { throw GraphOwnerRepositoryError.invalidRecord }
        let neighbors = Set(result.edges.map(\.edge).compactMap { edge -> String? in
            if edge.source == entityID { return edge.target }; if edge.target == entityID { return edge.source }; return nil
        })
        let selected = [focused] + Array(result.entities.filter { neighbors.contains(Self.id($0.id)) && $0.id != focused.id }.prefix(max(0, limit - 1)))
        let ids = Set(selected.map { Self.id($0.id) })
        let snapshot = KnowledgeGraphSnapshot(scope: result.scope, revision: result.revision,
            entities: selected.map(Self.entity), edges: result.edges.map(\.edge).filter { ids.contains($0.source) && ids.contains($0.target) },
            totalEntities: result.entities.count, uncertainRelationshipCount: result.uncertainCount, evidenceDateFilterAvailable: result.evidenceDateFilterAvailable)
        try publish(result) { try apply(snapshot) }
    }

    func publishEvidence(edgeID: String, filter: KnowledgeGraphFilter,
                         apply: @MainActor (KnowledgeGraphEvidenceResult) throws -> Void) async throws {
        let result = try await projection(filter: filter)
        guard let edge = result.edges.first(where: { $0.edge.id == edgeID }) else { throw GraphOwnerRepositoryError.invalidRecord }
        let value = KnowledgeGraphEvidenceResult(scope: result.scope, revision: result.revision, items: edge.citations)
        try publish(result) { try apply(value) }
    }

    /// Zero-LLM-call local query for Chat & Voice memory context.
    /// Fails closed (returns `nil`) when locked, indexing, rolled back via
    /// `DevFlags.graphConversationContext`, stale-scoped, or on alias miss so
    /// callers cleanly fall back to legacy `UserFactsMemory` + passage retrieval.
    func conversationContext(for query: String?, asOf: Date, maxCharacters: Int) async -> String? {
        guard DevFlags.graphConversationContext, !stopped, maxCharacters > 0 else { return nil }
        let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines)
        let boundedQuery = trimmed.flatMap { $0.isEmpty ? nil : String($0.suffix(1_200)) }
        let normalizedQuery = boundedQuery.map(GraphSearchCursor.normalize) ?? ""
        let queryTokens = Self.tokenize(normalizedQuery)
        let isHistorical = !normalizedQuery.isEmpty && Self.isHistoricalQuery(normalizedQuery, tokens: queryTokens)
        let isOverview = boundedQuery == nil || Self.isOverviewQuery(normalizedQuery)

        let result: Projection
        do {
            result = try await projection(filter: KnowledgeGraphFilter(), includeHistorical: isHistorical)
        } catch {
            return nil
        }

        let identities = Dictionary(uniqueKeysWithValues: result.entities.map { (Self.id($0.id), $0) })
        let matchedEntityIDs: Set<String>
        if !normalizedQuery.isEmpty {
            matchedEntityIDs = Set(
                result.entities
                    .filter { Self.matchesEntity($0, normalizedQuery: normalizedQuery, queryTokens: queryTokens) }
                    .map { Self.id($0.id) }
            )
        } else {
            matchedEntityIDs = []
        }

        let selectedEdges: [GroundedEdge]
        let includeEntityHeader: Bool
        if !matchedEntityIDs.isEmpty {
            selectedEdges = result.edges.filter {
                matchedEntityIDs.contains($0.edge.source) || matchedEntityIDs.contains($0.edge.target)
            }
            includeEntityHeader = false
        } else if isOverview {
            selectedEdges = result.edges
            includeEntityHeader = !result.entities.isEmpty
        } else {
            return nil
        }

        let sortedEdges = selectedEdges.sorted { lhs, rhs in
            let leftHistorical = lhs.wikiRelationship?.citations.contains { $0.assertion.status == .invalidated } ?? false
            let rightHistorical = rhs.wikiRelationship?.citations.contains { $0.assertion.status == .invalidated } ?? false
            if isHistorical, leftHistorical != rightHistorical {
                return leftHistorical && !rightHistorical
            }
            if !isHistorical, leftHistorical != rightHistorical {
                return !leftHistorical && rightHistorical
            }
            return lhs.edge.id < rhs.edge.id
        }

        var lines: [String] = []
        var usedChars = 0

        func appendLine(_ line: String) -> Bool {
            let sep = lines.isEmpty ? 0 : 1
            guard usedChars + sep + line.count <= maxCharacters else { return false }
            lines.append(line)
            usedChars += sep + line.count
            return true
        }

        if includeEntityHeader {
            var degree: [String: Int] = [:]
            for item in sortedEdges {
                degree[item.edge.source, default: 0] += 1
                degree[item.edge.target, default: 0] += 1
            }
            let topEntities = result.entities.sorted { lhs, rhs in
                let ld = degree[Self.id(lhs.id), default: 0]
                let rd = degree[Self.id(rhs.id), default: 0]
                if ld != rd { return ld > rd }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }.prefix(8)
            let summary = "Entities: " + topEntities.map { "\($0.name) (\($0.kind.rawValue))" }.joined(separator: ", ")
            if !appendLine(summary), summary.count > maxCharacters, maxCharacters >= 16 {
                _ = appendLine(String(summary.prefix(maxCharacters - 1)) + "…")
            }
        }

        for item in sortedEdges {
            guard let subject = identities[item.edge.source],
                  let object = identities[item.edge.target],
                  let evidence = item.citations.first else { continue }
            let assertion = item.wikiRelationship?.citations.first?.assertion
            let temporalTag = assertion.flatMap(Self.temporalAnnotation) ?? ""
            let source = GraphContextCitation.source(kind: evidence.sourceKind, id: evidence.sourceID)
            let excerpt = evidence.excerpt
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let core = "- \(subject.name) \(item.edge.predicate) \(object.name)\(temporalTag)"
            let full = "\(core) [\(source)]: \(excerpt)"
            if !appendLine(full) {
                if lines.isEmpty, core.count <= maxCharacters {
                    let remaining = maxCharacters - core.count
                    if remaining >= 8 {
                        let suffix = String(" [\(source)]: \(excerpt)".prefix(remaining - 1)) + "…"
                        _ = appendLine(core + suffix)
                    } else {
                        _ = appendLine(core)
                    }
                }
                break
            }
        }

        guard !lines.isEmpty else { return nil }
        let assembled = lines.joined(separator: "\n")
        guard assembled.count <= maxCharacters else { return nil }

        var output: String?
        do {
            try publish(result) {
                guard DevFlags.graphConversationContext,
                      resolver.accountID == result.scope.accountID,
                      resolver.keyGeneration == result.scope.keyGeneration else {
                    throw GraphOwnerRepositoryError.staleSession
                }
                output = assembled
            }
        } catch {
            return nil
        }
        return output
    }

    /// The caller must cancel any in-flight inference on invalidation and use
    /// the existing passage fallback when no grounded match is available.
    func publishContext(query: String, asOf: Date?, maxBytes: Int,
                        apply: @MainActor (GraphConversationContext?) throws -> Void) async throws {
        guard (1...8_192).contains(maxBytes), query.utf8.count <= 1_200 else { throw GraphOwnerRepositoryError.invalidRecord }
        let terms = query.split(whereSeparator: { $0.isWhitespace }).map { String($0).lowercased() }.filter { $0.count >= 3 }
        guard !terms.isEmpty else { try apply(nil); return }
        var filter = KnowledgeGraphFilter(); filter.asOf = asOf
        let result = try await projection(filter: filter)
        let identities = Dictionary(uniqueKeysWithValues: result.entities.map { (Self.id($0.id), $0) })
        var lines: [String] = []; var bytes = 0
        for item in result.edges {
            guard let subject = identities[item.edge.source], let object = identities[item.edge.target],
                  let evidence = item.citations.first else { continue }
            let searchable = ([subject.name, object.name, item.edge.predicate] + subject.aliases + object.aliases).joined(separator: " ").lowercased()
            guard terms.contains(where: { searchable.contains($0) }) else { continue }
            let source = GraphContextCitation.source(kind: evidence.sourceKind, id: evidence.sourceID)
            let line = "\(subject.name) \(item.edge.predicate) \(object.name) [\(source)]: \(evidence.excerpt)"
            let size = line.utf8.count + (lines.isEmpty ? 0 : 1)
            guard size <= maxBytes - bytes else { continue }
            lines.append(line); bytes += size
        }
        let value = lines.isEmpty ? nil : GraphConversationContext(scope: result.scope, revision: result.revision, text: lines.joined(separator: "\n"))
        try publish(result) { try apply(value) }
    }

    /// The consumer must apply synchronously within this callback, and combine
    /// any additional note observation fence before publishing its own state.
    func publishWikiGrounding(includeFullSources: Bool = false, apply: @MainActor (GraphWikiGrounding) throws -> Void) async throws {
        let result = try await projection(filter: KnowledgeGraphFilter(), includeWikiFullSources: includeFullSources)
        let grounding = GraphWikiGrounding(scope: result.scope, revision: result.revision,
            identities: result.entities, relationships: result.edges.compactMap(\.wikiRelationship),
            notes: result.owner.notes, memoryFacts: result.memoryFacts)
        try publish(result) {
            try apply(grounding)
            wikiProjection = Self.stripSources(result)
        }
    }

    /// Check the same owner and source epochs immediately at each action
    /// boundary. This does not close Firebase's pre-listener delivery gap.
    func validateWikiGrounding(revision: String) throws {
        try withCurrentWikiGrounding(revision: revision) { }
    }

    /// The consumer's actual synchronous action executes while both gates are held.
    func withCurrentWikiGrounding(revision: String, apply: () throws -> Void) throws {
        guard let result = wikiProjection, result.revision == revision else {
            throw GraphOwnerRepositoryError.staleSnapshot
        }
        try publish(result, apply: apply)
    }

    private func publish(_ result: Projection, apply: () throws -> Void) throws {
        guard !stopped else { throw KnowledgeGraphAvailabilityError.locked }
        #if DEBUG
        if let action = beforeNextPublish { beforeNextPublish = nil; action() }
        #endif
        let instant = now()
        guard instant >= result.capturedAt,
              result.nextTemporalBoundary.map({ instant < $0 }) ?? true else {
            invalidate()
            throw GraphOwnerRepositoryError.staleSnapshot
        }
        var actionError: Error?
        do {
            if let sourceObservation = result.sourceObservation {
                try ownerAccess.publish(result.owner) { _ in
                    try sourceObservation.withCurrent(result.sourceEpoch) { try apply() }
                }
            } else {
                guard resolver.accountID == result.scope.accountID,
                      resolver.keyGeneration == result.scope.keyGeneration else {
                    throw GraphOwnerRepositoryError.staleSession
                }
                try apply()
            }
        } catch { actionError = error }
        // The action can itself cross a boundary. Notify only after unwinding
        // both gates so observers can synchronously clear without deadlocking.
        let completedAt = now()
        guard completedAt >= result.capturedAt,
              result.nextTemporalBoundary.map({ completedAt < $0 }) ?? true else {
            invalidate()
            throw GraphOwnerRepositoryError.staleSnapshot
        }
        if let actionError { throw actionError }
    }

    private func projection(filter: KnowledgeGraphFilter, includeWikiFullSources: Bool = false,
                            includeHistorical: Bool = false) async throws -> Projection {
        guard !stopped else { throw KnowledgeGraphAvailabilityError.locked }
        if let from = filter.from, let until = filter.until, from >= until {
            throw KnowledgeGraphAvailabilityError.unsupportedFilter
        }
        let loadedMemoryFacts = await loadUserFacts?() ?? []
        let first: GraphOwnerSnapshot
        do {
            first = try await ownerAccess.confirmedSnapshot()
        } catch GraphOwnerRepositoryError.unavailable where !loadedMemoryFacts.isEmpty {
            return try memoryOnlyProjection(facts: loadedMemoryFacts, filter: filter)
        }
        guard resolver.accountID == first.accountID, resolver.keyGeneration == first.keyGeneration else {
            throw GraphOwnerRepositoryError.staleSession
        }
        guard first.staleRelationshipIDs.isEmpty else { throw KnowledgeGraphAvailabilityError.indexing }
        let relations = first.relationships.compactMap(\.value)
        let evidence = relations.flatMap(\.evidence)
        guard evidence.count <= 512 else { throw GraphOwnerRepositoryError.snapshotTooLarge }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let signature = Self.digest(try encoder.encode(evidence))
        if sourceObservation == nil || sourceSignature != signature {
            sourceObservation?.close()
            sourceObservation = try sourceFactory(first.accountID, evidence) { [weak self] in
                MainActor.assumeIsolated { self?.invalidate() }
            }
            sourceSignature = signature
        }
        guard let sourceObservation, let sourceEpoch = sourceObservation.currentEpoch() else {
            throw KnowledgeGraphAvailabilityError.indexing
        }
        let owner = try await ownerAccess.confirmedSnapshot()
        guard owner.revision == first.revision, owner.observationEpoch == first.observationEpoch,
              sourceObservation.isCurrent(sourceEpoch) else { throw GraphOwnerRepositoryError.staleSnapshot }
        let scope = KnowledgeGraphScope(accountID: owner.accountID, keyGeneration: owner.keyGeneration)
        let entities = owner.identities.compactMap(\.value)
            .filter { filter.kind == nil || $0.kind.rawValue == filter.kind }
            .sorted { Self.id($0.id) < Self.id($1.id) }
        let includedIDs = Set(entities.map { Self.id($0.id) })
        let instant = now()
        var nextBoundary = filter.asOf.flatMap { $0 > instant ? $0 : nil }
        func considerBoundary(_ date: Date?) {
            guard let date, date > instant else { return }
            if nextBoundary == nil || date < nextBoundary! { nextBoundary = date }
        }
        var grounded: [GroundedEdge] = []
        var fullSourceBudget = GraphFullSourceBudget()
        var uncertain = 0
        var allDatesAvailable = true
        var sawCitation = false
        for entry in owner.relationships {
            guard let relationship = entry.value,
                  includedIDs.contains(Self.id(relationship.subjectID)), includedIDs.contains(Self.id(relationship.objectID)) else { continue }
            var citations: [KnowledgeGraphEvidence] = []
            var wikiCitations: [GraphWikiGrounding.Citation] = []
            var unknown = false
            var invalid = false
            for item in relationship.evidence {
                sawCitation = true
                let result: GraphVerifiedAssertionEvidence
                do {
                    result = try await resolver.resolve(item)
                    try GraphAssertionEvidenceRules.validate(result.assertion, assertionID: item.assertionID, sourceID: item.sourceID)
                    try item.validateSourceGeneration(result.source)
                    guard result.source.sourceID == item.sourceID, result.source.digest == item.sourceDigest,
                          result.source.containsUserExcerpt(item.excerpt) else { throw GraphEvidenceError.invalidEvidence }
                } catch GraphEvidenceError.invalidEvidence { allDatesAvailable = false; invalid = true; continue }
                  catch GraphEvidenceError.invalidSource { allDatesAvailable = false; invalid = true; continue }
                  catch GraphEvidenceError.missingSource { allDatesAvailable = false; invalid = true; continue }
                  catch GraphEvidenceError.sourceChanged { allDatesAvailable = false; invalid = true; continue }
                guard sourceObservation.isCurrent(sourceEpoch) else { throw GraphOwnerRepositoryError.staleSnapshot }
                let recordedDate: Date?
                do { recordedDate = try item.recordedDate(in: result.source) }
                catch { allDatesAvailable = false; invalid = true; continue }
                if recordedDate == nil { allDatesAvailable = false }
                if filter.from != nil || filter.until != nil {
                    guard recordedDate != nil, let passageID = item.recordedPassageID,
                          let timestamp = result.source.passages.first(where: { $0.id == passageID })?.recordedTimestamp else {
                        unknown = true; continue
                    }
                    if let from = filter.from, try GraphRecordedDateOrdering.isBefore(timestamp, boundary: from) {
                        invalid = true; continue
                    }
                    if let until = filter.until, try !GraphRecordedDateOrdering.isBefore(timestamp, boundary: until) {
                        invalid = true; continue
                    }
                }
                considerBoundary(result.assertion.validFrom)
                considerBoundary(result.assertion.validTo)
                switch GraphTemporalEligibility.evaluate(result.assertion, asOf: filter.asOf, now: instant) {
                case .ineligible:
                    if includeHistorical, Self.isHistoricalEligible(result.assertion, now: instant) {
                        break
                    }
                    invalid = true; continue
                case .uncertain: unknown = true; continue
                case .eligible: break
                }
                if includeWikiFullSources { try fullSourceBudget.include(result.source) }
                wikiCitations.append(.init(evidence: item, assertion: result.assertion,
                                           source: includeWikiFullSources ? result.source : nil))
                let reference = try GraphEvidenceReference(item.sourceID)
                let kind: MemorySourceKind
                switch reference.kind {
                case .journal: kind = .journal
                case .chat: kind = .textChat
                case .call: kind = .voiceCall
                case .lifeStory: kind = .lifeStory
                }
                let citationID = Self.digest(try encoder.encode(item))
                citations.append(KnowledgeGraphEvidence(id: citationID, title: kind.label,
                    excerpt: item.excerpt, sourceKind: kind, sourceID: reference.documentID))
            }
            // Evidence records have no independent-support flag. Do not assume
            // the remaining citation supports the relation after any required
            // citation was rejected, deleted, changed or temporally uncertain.
            switch GraphRequiredCitationPolicy.decide(required: relationship.evidence.count,
                                                       valid: citations.count, invalid: invalid, uncertain: unknown) {
            case .withheld: continue
            case .uncertain: uncertain += 1; continue
            case .include: break
            }
            grounded.append(GroundedEdge(edge: KnowledgeGraphEdge(id: Self.id(relationship.id),
                source: Self.id(relationship.subjectID), target: Self.id(relationship.objectID),
                predicate: relationship.predicate), citations: citations,
                wikiRelationship: .init(decision: relationship, citations: wikiCitations)))
        }
        var memoryFactsByEntity: [UUID: [UserFact]] = [:]
        var allEntityList = owner.identities.compactMap(\.value)
        if !loadedMemoryFacts.isEmpty {
            let eligibleFacts = loadedMemoryFacts.filter { fact in
                fact.status != .rejected && !fact.subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            var entityByNormalizedKey: [String: GraphOwnerIdentity] = [:]
            for existing in allEntityList {
                entityByNormalizedKey[GraphSearchCursor.normalize(existing.name)] = existing
                for alias in existing.aliases {
                    entityByNormalizedKey[GraphSearchCursor.normalize(alias)] = existing
                }
            }
            var entitiesByEvidence: [EvidenceRef: Set<UUID>] = [:]
            var evidenceFactSample: [EvidenceRef: UserFact] = [:]
            for fact in eligibleFacts {
                let trimmedSubject = fact.subject.trimmingCharacters(in: .whitespacesAndNewlines)
                let normalized = GraphSearchCursor.normalize(trimmedSubject)
                guard !normalized.isEmpty else { continue }
                let entity: GraphOwnerIdentity
                if let existing = entityByNormalizedKey[normalized] {
                    entity = existing
                } else {
                    let kind = Self.identityKind(for: fact.category)
                    let syntheticID = Self.deterministicUUID(seed: "memory-entity|\(owner.accountID)|\(kind.rawValue)|\(normalized)")
                    let created = GraphOwnerIdentity(id: syntheticID, kind: kind, name: trimmedSubject, aliases: [])
                    entityByNormalizedKey[normalized] = created
                    allEntityList.append(created)
                    entity = created
                }
                memoryFactsByEntity[entity.id, default: []].append(fact)
                for rawRef in fact.evidence {
                    let ref = EvidenceRef(encoded: rawRef)
                    entitiesByEvidence[ref, default: []].insert(entity.id)
                    if evidenceFactSample[ref] == nil { evidenceFactSample[ref] = fact }
                }
            }
            let filteredEntities = allEntityList
                .filter { filter.kind == nil || $0.kind.rawValue == filter.kind }
                .sorted { Self.id($0.id) < Self.id($1.id) }
            let filteredIDSet = Set(filteredEntities.map(\.id))
            var pairEvidence: [String: (UUID, UUID, [KnowledgeGraphEvidence])] = [:]
            for (ref, ids) in entitiesByEvidence where ids.count >= 2 {
                let matching = ids.filter { filteredIDSet.contains($0) }.sorted { Self.id($0) < Self.id($1) }
                guard matching.count >= 2 else { continue }
                let sample = evidenceFactSample[ref]?.statement ?? "Shared memory source"
                let ev = KnowledgeGraphEvidence(
                    id: Self.digest(Data("memory-ev|\(ref.encoded)".utf8)),
                    title: ref.kind.label,
                    excerpt: sample,
                    sourceKind: ref.kind,
                    sourceID: ref.id
                )
                let cap = min(matching.count, 8)
                for i in 0..<cap {
                    for j in (i + 1)..<cap {
                        let a = matching[i], b = matching[j]
                        let pairKey = "\(Self.id(a))|\(Self.id(b))"
                        if var existing = pairEvidence[pairKey] {
                            if !existing.2.contains(where: { $0.id == ev.id }) {
                                existing.2.append(ev)
                                pairEvidence[pairKey] = existing
                            }
                        } else if pairEvidence.count < 240 {
                            pairEvidence[pairKey] = (a, b, [ev])
                        }
                    }
                }
            }
            let existingEdgePairs = Set(grounded.map { "\($0.edge.source)|\($0.edge.target)" })
            for (pairKey, (a, b, citations)) in pairEvidence.sorted(by: { $0.key < $1.key }) {
                guard !existingEdgePairs.contains(pairKey) else { continue }
                let edgeID = Self.id(Self.deterministicUUID(seed: "memory-edge|\(owner.accountID)|\(pairKey)"))
                grounded.append(GroundedEdge(
                    edge: KnowledgeGraphEdge(id: edgeID, source: Self.id(a), target: Self.id(b), predicate: "connected in memory"),
                    citations: citations,
                    wikiRelationship: nil
                ))
            }
        }
        let finalEntities = allEntityList
            .filter { filter.kind == nil || $0.kind.rawValue == filter.kind }
            .sorted { Self.id($0.id) < Self.id($1.id) }
        grounded.sort { $0.edge.id < $1.edge.id }
        // Include the temporal projection so an old wiki revision cannot be
        // reused after a boundary changes which relationships are eligible.
        let temporalIDs = grounded.map { $0.edge.id }.joined(separator: ",")
        let memoryDigest = memoryFactsByEntity.isEmpty ? "" : "|\(memoryFactsByEntity.count)|\(finalEntities.count)"
        let revision = Self.digest(Data("\(owner.revision)|\(sourceObservation.id.uuidString)|\(sourceEpoch)|\(temporalIDs)|\(uncertain)\(memoryDigest)".utf8))
        let allKinds = Array(Set(allEntityList.map { $0.kind.rawValue })).sorted()
        let result = Projection(scope: scope, revision: revision, entities: finalEntities, edges: grounded,
                                memoryFacts: memoryFactsByEntity, uncertainCount: uncertain,
                                evidenceDateFilterAvailable: sawCitation && allDatesAvailable, allKinds: allKinds, owner: owner, sourceObservation: sourceObservation, sourceEpoch: sourceEpoch,
                                capturedAt: instant, nextTemporalBoundary: nextBoundary)
        // No await occurs between the nested observed-change fences and return.
        try ownerAccess.publish(owner) { _ in
            try sourceObservation.withCurrent(sourceEpoch) { }
        }
        scheduleTemporalInvalidation(at: nextBoundary)
        return result
    }

    private func memoryOnlyProjection(facts: [UserFact], filter: KnowledgeGraphFilter) throws -> Projection {
        guard !stopped else { throw KnowledgeGraphAvailabilityError.locked }
        let accountID = resolver.accountID
        let keyGeneration = resolver.keyGeneration
        let scope = KnowledgeGraphScope(accountID: accountID, keyGeneration: keyGeneration)
        let eligibleFacts = facts.filter {
            $0.status != .rejected && !$0.subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        var allEntityList: [GraphOwnerIdentity] = []
        var entityByNormalizedKey: [String: GraphOwnerIdentity] = [:]
        var memoryFactsByEntity: [UUID: [UserFact]] = [:]
        var entitiesByEvidence: [EvidenceRef: Set<UUID>] = [:]
        var evidenceFactSample: [EvidenceRef: UserFact] = [:]
        for fact in eligibleFacts {
            let trimmedSubject = fact.subject.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = GraphSearchCursor.normalize(trimmedSubject)
            guard !normalized.isEmpty else { continue }
            let entity: GraphOwnerIdentity
            if let existing = entityByNormalizedKey[normalized] {
                entity = existing
            } else {
                let kind = Self.identityKind(for: fact.category)
                let syntheticID = Self.deterministicUUID(seed: "memory-entity|\(accountID)|\(kind.rawValue)|\(normalized)")
                let created = GraphOwnerIdentity(id: syntheticID, kind: kind, name: trimmedSubject, aliases: [])
                entityByNormalizedKey[normalized] = created
                allEntityList.append(created)
                entity = created
            }
            memoryFactsByEntity[entity.id, default: []].append(fact)
            for rawRef in fact.evidence {
                let ref = EvidenceRef(encoded: rawRef)
                entitiesByEvidence[ref, default: []].insert(entity.id)
                if evidenceFactSample[ref] == nil { evidenceFactSample[ref] = fact }
            }
        }
        let finalEntities = allEntityList
            .filter { filter.kind == nil || $0.kind.rawValue == filter.kind }
            .sorted { Self.id($0.id) < Self.id($1.id) }
        let filteredIDSet = Set(finalEntities.map(\.id))
        var pairEvidence: [String: (UUID, UUID, [KnowledgeGraphEvidence])] = [:]
        for (ref, ids) in entitiesByEvidence where ids.count >= 2 {
            let matching = ids.filter { filteredIDSet.contains($0) }.sorted { Self.id($0) < Self.id($1) }
            guard matching.count >= 2 else { continue }
            let sample = evidenceFactSample[ref]?.statement ?? "Shared memory source"
            let ev = KnowledgeGraphEvidence(
                id: Self.digest(Data("memory-ev|\(ref.encoded)".utf8)),
                title: ref.kind.label,
                excerpt: sample,
                sourceKind: ref.kind,
                sourceID: ref.id
            )
            let cap = min(matching.count, 8)
            for i in 0..<cap {
                for j in (i + 1)..<cap {
                    let a = matching[i], b = matching[j]
                    let pairKey = "\(Self.id(a))|\(Self.id(b))"
                    if var existing = pairEvidence[pairKey] {
                        if !existing.2.contains(where: { $0.id == ev.id }) {
                            existing.2.append(ev)
                            pairEvidence[pairKey] = existing
                        }
                    } else if pairEvidence.count < 240 {
                        pairEvidence[pairKey] = (a, b, [ev])
                    }
                }
            }
        }
        var grounded: [GroundedEdge] = []
        for (pairKey, (a, b, citations)) in pairEvidence.sorted(by: { $0.key < $1.key }) {
            let edgeID = Self.id(Self.deterministicUUID(seed: "memory-edge|\(accountID)|\(pairKey)"))
            grounded.append(GroundedEdge(
                edge: KnowledgeGraphEdge(id: edgeID, source: Self.id(a), target: Self.id(b), predicate: "connected in memory"),
                citations: citations,
                wikiRelationship: nil
            ))
        }
        grounded.sort { $0.edge.id < $1.edge.id }
        let allKinds = Array(Set(allEntityList.map { $0.kind.rawValue })).sorted()
        let revision = Self.digest(Data("memory-only|\(accountID)|\(finalEntities.count)|\(grounded.count)|\(eligibleFacts.count)".utf8))
        let syntheticOwner = GraphOwnerSnapshot(
            accountID: accountID, keyGeneration: keyGeneration, revision: revision,
            identities: [], relationships: [], staleRelationshipIDs: [], notes: [], observationEpoch: 0
        )
        return Projection(
            scope: scope, revision: revision, entities: finalEntities, edges: grounded,
            memoryFacts: memoryFactsByEntity, uncertainCount: 0, evidenceDateFilterAvailable: false,
            allKinds: allKinds, owner: syntheticOwner, sourceObservation: nil, sourceEpoch: 0,
            capturedAt: now(), nextTemporalBoundary: nil
        )
    }

    private func scheduleTemporalInvalidation(at boundary: Date?) {
        guard let boundary else { return }
        if let scheduledTemporalBoundary, scheduledTemporalBoundary <= boundary { return }
        temporalTimer?.invalidate()
        scheduledTemporalBoundary = boundary
        let remaining = GraphTemporalDeadline.delay(until: boundary, now: now())
        temporalTimer = Timer.scheduledTimer(withTimeInterval: max(0.001, remaining), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.temporalTimer = nil
                self.scheduledTemporalBoundary = nil
                self.invalidate()
            }
        }
    }

    private static func isHistoricalEligible(_ fact: UserFact, now: Date) -> Bool {
        guard fact.status == .invalidated else { return false }
        guard fact.validFrom != nil || fact.validTo != nil else { return false }
        if let from = fact.validFrom, from > now { return false }
        if let to = fact.validTo, to > now { return false }
        if let from = fact.validFrom, let to = fact.validTo, to <= from { return false }
        return true
    }

    private static let historicalTokens: Set<String> = [
        "why", "when", "before", "paused", "stopped", "ended", "previously", "formerly", "history", "ago"
    ]
    private static let historicalPhrases = [
        "used to", "back then", "last year", "last month"
    ]
    private static let overviewPhrases = [
        "catch me up", "catch up", "overview", "summary", "summarize",
        "what's going on", "whats going on", "what is going on",
        "update me", "what's new", "whats new", "how are things"
    ]

    private static func tokenize(_ normalized: String) -> Set<String> {
        Set(normalized.split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 2 })
    }

    private static func isHistoricalQuery(_ normalized: String, tokens: Set<String>) -> Bool {
        if !tokens.isDisjoint(with: historicalTokens) { return true }
        return historicalPhrases.contains { normalized.contains($0) }
    }

    private static func isOverviewQuery(_ normalized: String) -> Bool {
        overviewPhrases.contains { normalized.contains($0) }
    }

    private static func matchesEntity(_ identity: GraphOwnerIdentity, normalizedQuery: String,
                                      queryTokens: Set<String>) -> Bool {
        for candidate in [identity.name] + identity.aliases {
            let norm = GraphSearchCursor.normalize(candidate)
            guard norm.count >= 2 else { continue }
            let parts = norm.split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 2 }
            guard !parts.isEmpty else { continue }
            if parts.count == 1 {
                if queryTokens.contains(parts[0]) { return true }
            } else if normalizedQuery.contains(norm) || parts.allSatisfy({ queryTokens.contains($0) }) {
                return true
            }
        }
        return false
    }

    private static let shortDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private static func temporalAnnotation(_ fact: UserFact) -> String? {
        let from = fact.validFrom.map { shortDateFormatter.string(from: $0) }
        let to = fact.validTo.map { shortDateFormatter.string(from: $0) }
        let range: String?
        switch (from, to) {
        case let (start?, end?): range = "[\(start)..\(end)]"
        case let (start?, nil): range = "[since \(start)]"
        case let (nil, end?): range = "[until \(end)]"
        case (nil, nil): range = nil
        }
        if fact.status == .invalidated {
            return range.map { " \($0) (historical)" } ?? " (historical)"
        }
        return range.map { " \($0)" }
    }

    private static func identityKind(for category: UserFactCategory) -> GraphOwnerIdentity.Kind {
        switch category {
        case .person: return .person
        case .work, .goal: return .project
        case .place: return .place
        case .event: return .event
        case .interest, .identity: return .other
        }
    }

    private static func deterministicUUID(seed: String) -> UUID {
        let bytes = Array(SHA256.hash(data: Data(seed.utf8)))
        var tuple: uuid_t = (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], (bytes[6] & 0x0F) | 0x50, bytes[7],
            (bytes[8] & 0x3F) | 0x80, bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        )
        return UUID(uuid: tuple)
    }

    private static func id(_ value: UUID) -> String { value.uuidString.lowercased() }
    private static func entity(_ value: GraphOwnerIdentity) -> KnowledgeGraphEntity {
        KnowledgeGraphEntity(id: id(value.id), label: value.name, kind: value.kind.rawValue)
    }
    private static func digest(_ value: Data) -> String {
        SHA256.hash(data: value).map { String(format: "%02x", $0) }.joined()
    }
}
