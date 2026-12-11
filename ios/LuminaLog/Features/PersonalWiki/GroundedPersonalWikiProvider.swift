import Foundation

@MainActor
protocol WikiGroundingAccess: AnyObject {
    func publishWikiGrounding(includeFullSources: Bool, apply: @MainActor (GraphWikiGrounding) throws -> Void) async throws
    func withCurrentWikiGrounding(revision: String, apply: () throws -> Void) throws
    func observeInvalidation(_ handler: @escaping @MainActor () -> Void) -> any KnowledgeGraphInvalidationObservation
}

extension ScopedKnowledgeGraphRepository: WikiGroundingAccess {}

@MainActor
private final class GroundedWikiObservation: PersonalWikiObservation {
    private var observation: (any KnowledgeGraphInvalidationObservation)?
    init(_ observation: any KnowledgeGraphInvalidationObservation) { self.observation = observation }
    func cancel() { observation?.cancel(); observation = nil }
}

/// Captures only the current grounded graph, under the same owner and source
/// observation gates used for graph publication. Full-source export accepts
/// only verified owner-entered text journals, with explicit caller opt-in.
@MainActor
final class GroundedPersonalWikiProvider: PersonalWikiSnapshotProvider {
    private let graph: any WikiGroundingAccess
    private var current: PersonalWikiSnapshot.Identity?

    init(graph: any WikiGroundingAccess) { self.graph = graph }

    var supportsFullSources: Bool { true }

    func publishSnapshot(includeFullSources: Bool, apply: @MainActor (PersonalWikiSnapshot) throws -> Void) async throws {
        try await graph.publishWikiGrounding(includeFullSources: includeFullSources) { grounding in
            let snapshot = try Self.makeSnapshot(grounding, includeFullSources: includeFullSources)
            try apply(snapshot)
            current = snapshot.identity
        }
    }

    func withCurrent(_ identity: PersonalWikiSnapshot.Identity, apply: () throws -> Void) throws {
        guard current == identity else { throw PersonalWikiError.invalidIdentity }
        try graph.withCurrentWikiGrounding(revision: identity.revision, apply: apply)
    }

    func observeInvalidation(_ handler: @escaping @MainActor () -> Void) -> any PersonalWikiObservation {
        GroundedWikiObservation(graph.observeInvalidation { [weak self] in
            self?.current = nil
            handler()
        })
    }

    private static func makeSnapshot(_ grounding: GraphWikiGrounding, includeFullSources: Bool) throws -> PersonalWikiSnapshot {
        let identity = PersonalWikiSnapshot.Identity(accountID: grounding.scope.accountID,
            keyGeneration: grounding.scope.keyGeneration, revision: grounding.revision)
        let ids = Dictionary(uniqueKeysWithValues: grounding.identities.map { ($0.id, $0) })
        var facts: [UUID: [PersonalWikiSnapshot.Fact]] = [:]
        var related: [UUID: Set<String>] = [:]
        var sources: [String: PersonalWikiSnapshot.Source] = [:]
        var excerpts: [String: Set<String>] = [:]
        var fullBodies: [String: String] = [:]
        for item in grounding.relationships {
            let relation = item.decision
            guard let subject = ids[relation.subjectID], let object = ids[relation.objectID], !item.citations.isEmpty else {
                throw PersonalWikiError.invalidIdentity
            }
            var sourceIDs: [String] = []
            for citation in item.citations {
                let evidence = citation.evidence
                let reference = try GraphEvidenceReference(evidence.sourceID)
                if includeFullSources {
                    guard let source = citation.source else { throw PersonalWikiError.missingFullSource }
                    guard reference.kind == .journal, source.sourceID == evidence.sourceID,
                          source.digest == evidence.sourceDigest, source.passages.count == 1,
                          let passage = source.passages.first, passage.id == "body",
                          source.containsUserExcerpt(evidence.excerpt) else {
                        throw PersonalWikiError.missingFullSource
                    }
                    if let previous = fullBodies[evidence.sourceID], previous != passage.text {
                        throw PersonalWikiError.invalidIdentity
                    }
                    fullBodies[evidence.sourceID] = passage.text
                }
                if let existing = sources[evidence.sourceID], existing.revision != evidence.sourceDigest {
                    throw PersonalWikiError.invalidIdentity
                }
                let title: String
                switch reference.kind {
                case .journal: title = "Journal"
                case .chat: title = "Chat"
                case .call: title = "Call"
                case .lifeStory: title = "Life Story"
                }
                sources[evidence.sourceID] = .init(id: evidence.sourceID, revision: evidence.sourceDigest,
                                                  title: title, excerpt: "", fullText: nil)
                excerpts[evidence.sourceID, default: []].insert(evidence.excerpt)
                sourceIDs.append(evidence.sourceID)
            }
            let fact = PersonalWikiSnapshot.Fact(id: relation.id.uuidString.lowercased(),
                statement: "\(subject.name) \(relation.predicate) \(object.name)", status: .current,
                validFrom: nil, validTo: nil, sourceIDs: Array(Set(sourceIDs)).sorted())
            facts[subject.id, default: []].append(fact)
            facts[object.id, default: []].append(fact)
            related[subject.id, default: []].insert(object.id.uuidString.lowercased())
            related[object.id, default: []].insert(subject.id.uuidString.lowercased())
        }
        let noteValues = Dictionary(uniqueKeysWithValues: grounding.notes.compactMap { entry in
            entry.value.map { (entry.id, $0.markdown) }
        })
        let pages = grounding.identities.map { entity in
            var pageFacts = facts[entity.id] ?? []
            let existingIDs = Set(pageFacts.map(\.id))
            for memoryFact in grounding.memoryFacts[entity.id] ?? [] where memoryFact.status != .rejected {
                let factID = "memory:\(memoryFact.id)"
                guard !existingIDs.contains(factID) else { continue }
                let status: PersonalWikiSnapshot.Fact.Status = memoryFact.status == .active ? .current : .historical
                pageFacts.append(PersonalWikiSnapshot.Fact(
                    id: factID,
                    statement: memoryFact.statement,
                    status: status,
                    validFrom: memoryFact.validFrom,
                    validTo: memoryFact.validTo,
                    sourceIDs: []
                ))
            }
            return PersonalWikiSnapshot.Page(entityID: entity.id.uuidString.lowercased(), title: entity.name,
                facts: pageFacts, relatedEntityIDs: Array(related[entity.id] ?? []).sorted(),
                ownerNotes: noteValues[entity.id] ?? "")
        }
        let sourceValues = sources.values.map { source in
            PersonalWikiSnapshot.Source(id: source.id, revision: source.revision, title: source.title,
                excerpt: (excerpts[source.id] ?? []).sorted().joined(separator: "\n\n"), fullText: fullBodies[source.id])
        }
        return PersonalWikiSnapshot(identity: identity, pages: pages, sources: sourceValues,
                                    verifiedNotesRevision: grounding.revision)
    }
}
