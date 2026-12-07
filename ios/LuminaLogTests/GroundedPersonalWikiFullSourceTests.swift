import Foundation
import XCTest
@testable import LuminaLog

@MainActor
private final class FullSourceObservation: KnowledgeGraphInvalidationObservation {
    func cancel() {}
}

@MainActor
private final class FullSourceGrounding: WikiGroundingAccess {
    let grounding: GraphWikiGrounding
    var current = true
    init(_ grounding: GraphWikiGrounding) { self.grounding = grounding }
    func publishWikiGrounding(includeFullSources: Bool, apply: @MainActor (GraphWikiGrounding) throws -> Void) async throws {
        guard current else { throw PersonalWikiError.invalidIdentity }
        try apply(grounding)
    }
    func withCurrentWikiGrounding(revision: String, apply: () throws -> Void) throws {
        guard current, revision == grounding.revision else { throw PersonalWikiError.invalidIdentity }
        try apply()
    }
    func observeInvalidation(_ handler: @escaping @MainActor () -> Void) -> any KnowledgeGraphInvalidationObservation {
        FullSourceObservation()
    }
}

@MainActor
final class GroundedPersonalWikiFullSourceTests: XCTestCase {
    private func fixture(mixed: Bool = false) throws -> FullSourceGrounding {
        let subject = GraphOwnerIdentity(id: UUID(), kind: .person, name: "Maya", aliases: [])
        let object = GraphOwnerIdentity(id: UUID(), kind: .project, name: "Garden", aliases: [])
        let journal = try GraphEvidenceSource.make(sourceID: "journal:one", passages: [.init(id: "body", text: "Maya started Garden. Private ending.")], generation: 1)
        let journalEvidence = GraphOwnerEvidence(sourceID: journal.sourceID, sourceDigest: journal.digest,
                                                 assertionID: "fact", excerpt: "Maya started Garden", sourceGeneration: 1)
        var citations = [GraphWikiGrounding.Citation(evidence: journalEvidence, assertion: UserFactFixtures.fact("fact"), source: journal)]
        if mixed {
            let chat = try GraphEvidenceSource.make(sourceID: "chat:two", passages: [.init(id: "message", text: "Maya started Garden")], generation: 1)
            let evidence = GraphOwnerEvidence(sourceID: chat.sourceID, sourceDigest: chat.digest,
                                               assertionID: "fact2", excerpt: "Maya started Garden", sourceGeneration: 1)
            citations.append(.init(evidence: evidence, assertion: UserFactFixtures.fact("fact2"), source: chat))
        }
        let relation = GraphOwnerRelationship(id: UUID(), subjectID: subject.id, subjectRevision: 1, predicate: "started",
                                              objectID: object.id, objectRevision: 1, evidence: citations.map(\.evidence))
        return FullSourceGrounding(.init(scope: .init(accountID: "owner", keyGeneration: UUID()), revision: "revision",
            identities: [subject, object], relationships: [.init(decision: relation, citations: citations)], notes: []))
    }

    func testFullJournalBodyRequiresOptInAndExportUsesVerifiedBody() async throws {
        let provider = GroundedPersonalWikiProvider(graph: try fixture())
        var excerpts: PersonalWikiSnapshot?
        try await provider.publishSnapshot(includeFullSources: false) { excerpts = $0 }
        XCTAssertNil(try XCTUnwrap(excerpts).sources.first?.fullText)
        var full: PersonalWikiSnapshot?
        try await provider.publishSnapshot(includeFullSources: true) { full = $0 }
        let snapshot = try XCTUnwrap(full)
        XCTAssertEqual(snapshot.sources.first?.fullText, "Maya started Garden. Private ending.")
        let docs = try PersonalWikiCompiler().compile(snapshot, sourceScope: .fullSources)
        XCTAssertTrue(docs.contains { $0.markdown.contains("Private ending.") })
    }

    func testMixedUnsupportedSourcesFailBeforeSnapshotPublication() async throws {
        let provider = GroundedPersonalWikiProvider(graph: try fixture(mixed: true))
        var applied = false
        do {
            try await provider.publishSnapshot(includeFullSources: true) { _ in applied = true }
            XCTFail("Mixed journal and chat full export must fail")
        } catch { XCTAssertEqual(error as? PersonalWikiError, .missingFullSource) }
        XCTAssertFalse(applied)
    }
}
