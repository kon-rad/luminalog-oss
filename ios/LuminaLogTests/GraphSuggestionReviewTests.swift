import XCTest
@testable import LuminaLog

@MainActor
private final class ReviewObservation: GraphReviewObservation {
    func cancel() {}
}

@MainActor
private final class ReviewProvider: GraphSuggestionReviewProvider {
    var value: GraphReviewSnapshot
    var relationshipCalls = 0
    var lastRecordedPassage: GraphReviewRecordedPassage?
    var mentionCalls = 0
    var relationshipHandler: (() async throws -> Void)?
    var invalidation: (@MainActor () -> Void)?
    init(_ value: GraphReviewSnapshot) { self.value = value }
    func publishCapture(apply: @MainActor (GraphReviewSnapshot) throws -> Void) async throws { try apply(value) }
    func validate(_ identity: GraphReviewIdentity) throws {
        guard identity == value.identity else { throw GraphReviewError.staleSelection }
    }
    func observeInvalidation(_ handler: @escaping @MainActor () -> Void) -> any GraphReviewObservation {
        invalidation = handler
        return ReviewObservation()
    }
    func acceptMention(expected: GraphReviewIdentity, mentionID: String, choice: GraphReviewEntityChoice) async throws {
        mentionCalls += 1
    }
    func acceptRelationship(expected: GraphReviewIdentity, relationshipIndex: Int, subjectID: UUID, objectID: UUID, assertionID: String,
                            recordedPassage: GraphReviewRecordedPassage?) async throws {
        relationshipCalls += 1
        lastRecordedPassage = recordedPassage
        if let relationshipHandler { try await relationshipHandler() }
    }
}

@MainActor
final class GraphSuggestionReviewTests: XCTestCase {
    func testRecordedDateRequiresOneDatedMatchingPassage() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let passage = GraphEvidencePassage(id: "body", text: "Maya met Ada", recordedAt: date,
            recordedTimestamp: .init(seconds: 1_700_000_000, nanoseconds: 0))
        let source = try GraphEvidenceSource.make(sourceID: "journal:one", passages: [passage], generation: 1)
        let selected = try XCTUnwrap(GraphReviewRecordedPassage.unique(in: source, excerpt: "met Ada"))
        XCTAssertEqual(selected.id, "body")
        XCTAssertEqual(selected.recordedAt, date)
        XCTAssertEqual(selected.digest, try source.recordedPassageDigest(id: "body"))
        let ambiguous = try GraphEvidenceSource.make(sourceID: "journal:one", passages: [passage,
            .init(id: "other", text: "Maya met Ada", recordedAt: nil)], generation: 1)
        XCTAssertNil(GraphReviewRecordedPassage.unique(in: ambiguous, excerpt: "met Ada"))
        let undated = try GraphEvidenceSource.make(sourceID: "journal:one", passages: [.init(id: "body", text: passage.text)], generation: 1)
        XCTAssertNil(GraphReviewRecordedPassage.unique(in: undated, excerpt: "met Ada"))
        let legacyDateOnly = try GraphEvidenceSource.make(sourceID: "journal:one", passages: [
            .init(id: "body", text: passage.text, recordedAt: date)], generation: 1)
        XCTAssertNil(GraphReviewRecordedPassage.unique(in: legacyDateOnly, excerpt: "met Ada"))
        XCTAssertNil(GraphReviewRecordedPassage.unique(in: source, excerpt: "not present"))
    }
    func testReviewProofDistinguishesSubDatePrecisionTimestamps() throws {
        let firstTime = GraphEvidenceTimestamp(seconds: 1_700_000_000, nanoseconds: 1)
        let secondTime = GraphEvidenceTimestamp(seconds: 1_700_000_000, nanoseconds: 2)
        XCTAssertEqual(firstTime.date, secondTime.date)
        let first = try GraphEvidenceSource.make(sourceID: "journal:one", passages: [
            .init(id: "body", text: "Maya met Ada", recordedAt: firstTime.date, recordedTimestamp: firstTime)], generation: 1)
        let second = try GraphEvidenceSource.make(sourceID: "journal:one", passages: [
            .init(id: "body", text: "Maya met Ada", recordedAt: secondTime.date, recordedTimestamp: secondTime)], generation: 1)
        let oldProof = try XCTUnwrap(GraphReviewRecordedPassage.unique(in: first, excerpt: "met Ada"))
        let newProof = try XCTUnwrap(GraphReviewRecordedPassage.unique(in: second, excerpt: "met Ada"))
        XCTAssertNotEqual(oldProof, newProof)
    }

    func testSameNamesNeedDistinctContextBeforeSelection() {
        let a = GraphReviewAcceptedEntity(id: UUID(), name: "Maya", kind: "person", context: nil)
        let b = GraphReviewAcceptedEntity(id: UUID(), name: "maya", kind: "person", context: nil)
        XCTAssertTrue(GraphReviewDisambiguation.selectable([a, b], kind: "person").isEmpty)
        let c = GraphReviewAcceptedEntity(id: a.id, name: a.name, kind: a.kind, context: "Sister")
        let d = GraphReviewAcceptedEntity(id: b.id, name: b.name, kind: b.kind, context: "Colleague")
        XCTAssertEqual(Set(GraphReviewDisambiguation.selectable([c, d], kind: "person").map(\.id)), [a.id, b.id])
        let ambiguous = GraphReviewAcceptedEntity(id: b.id, name: b.name, kind: b.kind, context: "sister")
        XCTAssertTrue(GraphReviewDisambiguation.selectable([c, ambiguous], kind: "person").isEmpty)
    }

    func testRelationshipRejectsWrongEndpointKindBeforeProviderCall() async throws {
        let personA = GraphReviewAcceptedEntity(id: UUID(), name: "Maya", kind: "person", context: nil)
        let personB = GraphReviewAcceptedEntity(id: UUID(), name: "Ada", kind: "person", context: nil)
        let place = GraphReviewAcceptedEntity(id: UUID(), name: "Garden", kind: "place", context: nil)
        let quote = "Maya and Ada met."
        let digest = try GraphEvidenceSource.make(sourceID: "journal:synthetic", passages: [.init(id: "body", text: quote)], generation: 1).digest
        let source = GraphCandidateSource(sourceID: "journal:synthetic", revision: 1, sourceDigest: digest, userPassages: [quote], sourceGeneration: 1)
        let record = GraphCandidateRecord(version: 1, sourceID: source.sourceID, sourceRevision: 1, sourceDigest: digest,
            mentions: [.init(id: "m1", kind: .person, surface: "Maya", excerpt: quote),
                       .init(id: "m2", kind: .person, surface: "Ada", excerpt: quote)],
            relationships: [.init(subjectID: "m1", predicate: "met", objectID: "m2", excerpt: quote)], sourceGeneration: 1)
        let identity = GraphReviewIdentity(scope: .init(accountID: "alice", keyGeneration: UUID()),
            sourceID: source.sourceID, sourceRevision: 1, sourceDigest: digest,
            candidateRevision: "candidate", permissionRevision: "permission", sourceGeneration: 1)
        let provider = ReviewProvider(GraphReviewSnapshot(identity: identity, sourceTitle: "Journal",
            source: source, record: record, acceptedEntities: [personA, personB, place], citingFacts: [.init(id: "fact", statement: "They met")]))
        let model = GraphSuggestionReviewModel(provider: provider)
        await model.reload()
        XCTAssertEqual(model.state, .ready)
        await model.acceptRelationship(expected: identity, index: 0, subjectID: personA.id, objectID: place.id, assertionID: "fact")
        XCTAssertEqual(provider.relationshipCalls, 0)
        XCTAssertTrue(model.decisionFailed)
        await model.acceptRelationship(expected: identity, index: 0, subjectID: personA.id, objectID: personB.id, assertionID: "unverified")
        XCTAssertEqual(provider.relationshipCalls, 0)
        await model.acceptRelationship(expected: identity, index: 0, subjectID: personA.id, objectID: personB.id, assertionID: "fact")
        XCTAssertEqual(provider.relationshipCalls, 1)
    }

    func testRelationshipRejectsForgedRecordedDateAndPassesSelectedProof() async throws {
        let a = GraphReviewAcceptedEntity(id: UUID(), name: "Maya", kind: "person", context: nil)
        let b = GraphReviewAcceptedEntity(id: UUID(), name: "Ada", kind: "person", context: nil)
        let text = "Maya met Ada."
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let source = try GraphEvidenceSource.make(sourceID: "journal:synthetic", passages: [.init(id: "body", text: text, recordedAt: date,
            recordedTimestamp: .init(seconds: 1_700_000_000, nanoseconds: 0))], generation: 1)
        let candidates = GraphCandidateSource(sourceID: source.sourceID, revision: 1, sourceDigest: source.digest, userPassages: [text], sourceGeneration: 1)
        let record = GraphCandidateRecord(version: 1, sourceID: source.sourceID, sourceRevision: 1, sourceDigest: source.digest,
            mentions: [.init(id: "m1", kind: .person, surface: "Maya", excerpt: text),
                       .init(id: "m2", kind: .person, surface: "Ada", excerpt: text)],
            relationships: [.init(subjectID: "m1", predicate: "met", objectID: "m2", excerpt: text)], sourceGeneration: 1)
        let identity = GraphReviewIdentity(scope: .init(accountID: "alice", keyGeneration: UUID()), sourceID: source.sourceID,
            sourceRevision: 1, sourceDigest: source.digest, candidateRevision: "candidate", permissionRevision: "permission", sourceGeneration: 1)
        let provider = ReviewProvider(GraphReviewSnapshot(identity: identity, sourceTitle: "Journal", source: candidates,
            record: record, acceptedEntities: [a, b], datedSource: source, citingFacts: [.init(id: "fact", statement: "They met")]))
        let model = GraphSuggestionReviewModel(provider: provider)
        await model.reload()
        let proof = try XCTUnwrap(GraphReviewRecordedPassage.unique(in: source, excerpt: text))
        let forged = GraphReviewRecordedPassage(id: proof.id, digest: proof.digest, recordedAt: date.addingTimeInterval(1))
        await model.acceptRelationship(expected: identity, index: 0, subjectID: a.id, objectID: b.id, assertionID: "fact", recordedPassage: forged)
        XCTAssertEqual(provider.relationshipCalls, 0)
        await model.acceptRelationship(expected: identity, index: 0, subjectID: a.id, objectID: b.id, assertionID: "fact", recordedPassage: proof)
        XCTAssertEqual(provider.relationshipCalls, 1)
        XCTAssertEqual(provider.lastRecordedPassage, proof)
    }

    func testModelRejectsAmbiguousExistingIdentity() async throws {
        let a = GraphReviewAcceptedEntity(id: UUID(), name: "Maya", kind: "person", context: nil)
        let b = GraphReviewAcceptedEntity(id: UUID(), name: "Maya", kind: "person", context: nil)
        let digest = try GraphEvidenceSource.make(sourceID: "journal:synthetic", passages: [.init(id: "body", text: "Maya walked.")], generation: 1).digest
        let source = GraphCandidateSource(sourceID: "journal:synthetic", revision: 1, sourceDigest: digest, userPassages: ["Maya walked."], sourceGeneration: 1)
        let record = GraphCandidateRecord(version: 1, sourceID: source.sourceID, sourceRevision: 1, sourceDigest: digest,
            mentions: [.init(id: "m1", kind: .person, surface: "Maya", excerpt: "Maya walked.")], relationships: [], sourceGeneration: 1)
        let identity = GraphReviewIdentity(scope: .init(accountID: "alice", keyGeneration: UUID()),
            sourceID: source.sourceID, sourceRevision: 1, sourceDigest: digest,
            candidateRevision: "candidate", permissionRevision: "permission", sourceGeneration: 1)
        let provider = ReviewProvider(GraphReviewSnapshot(identity: identity, sourceTitle: "Journal",
            source: source, record: record, acceptedEntities: [a, b]))
        let model = GraphSuggestionReviewModel(provider: provider)
        await model.reload()
        await model.acceptMention(expected: identity, mentionID: "m1", choice: .existing(a.id))
        XCTAssertEqual(provider.mentionCalls, 0)
        XCTAssertTrue(model.decisionFailed)
    }

    func testOldDecisionErrorCannotAffectNewSession() async throws {
        let personA = GraphReviewAcceptedEntity(id: UUID(), name: "Maya", kind: "person", context: nil)
        let personB = GraphReviewAcceptedEntity(id: UUID(), name: "Ada", kind: "person", context: nil)
        let quote = "Maya and Ada met."
        let digest = try GraphEvidenceSource.make(sourceID: "journal:synthetic", passages: [.init(id: "body", text: quote)], generation: 1).digest
        let source = GraphCandidateSource(sourceID: "journal:synthetic", revision: 1, sourceDigest: digest, userPassages: [quote], sourceGeneration: 1)
        let record = GraphCandidateRecord(version: 1, sourceID: source.sourceID, sourceRevision: 1, sourceDigest: digest,
            mentions: [.init(id: "m1", kind: .person, surface: "Maya", excerpt: quote),
                       .init(id: "m2", kind: .person, surface: "Ada", excerpt: quote)],
            relationships: [.init(subjectID: "m1", predicate: "met", objectID: "m2", excerpt: quote)], sourceGeneration: 1)
        let identity = GraphReviewIdentity(scope: .init(accountID: "alice", keyGeneration: UUID()),
            sourceID: source.sourceID, sourceRevision: 1, sourceDigest: digest,
            candidateRevision: "candidate", permissionRevision: "permission", sourceGeneration: 1)
        let provider = ReviewProvider(GraphReviewSnapshot(identity: identity, sourceTitle: "Journal",
            source: source, record: record, acceptedEntities: [personA, personB], citingFacts: [.init(id: "fact", statement: "They met")]))
        var pending: CheckedContinuation<Void, Error>?
        provider.relationshipHandler = { try await withCheckedThrowingContinuation { pending = $0 } }
        let model = GraphSuggestionReviewModel(provider: provider)
        await model.reload()
        let decision = Task { await model.acceptRelationship(expected: identity, index: 0,
                                                              subjectID: personA.id, objectID: personB.id, assertionID: "fact") }
        while pending == nil { await Task.yield() }
        provider.invalidation?()
        await model.reload()
        pending?.resume(throwing: GraphReviewError.staleSelection)
        await decision.value
        XCTAssertEqual(model.state, .ready)
        XCTAssertFalse(model.decisionFailed)
    }

    func testReviewRejectsIdentityWhoseSourceDigestDoesNotMatch() async throws {
        let sourceID = "journal:synthetic"
        let text = "Maya walked."
        let digest = try GraphEvidenceSource.make(sourceID: sourceID, passages: [.init(id: "body", text: text)], generation: 1).digest
        let otherDigest = String(repeating: digest == String(repeating: "0", count: 64) ? "1" : "0", count: 64)
        let source = GraphCandidateSource(sourceID: sourceID, revision: 1, sourceDigest: digest, userPassages: [text], sourceGeneration: 1)
        let record = GraphCandidateRecord(version: 1, sourceID: sourceID, sourceRevision: 1, sourceDigest: digest,
            mentions: [.init(id: "m1", kind: .person, surface: "Maya", excerpt: text)], relationships: [], sourceGeneration: 1)
        let identity = GraphReviewIdentity(scope: .init(accountID: "alice", keyGeneration: UUID()),
            sourceID: sourceID, sourceRevision: 1, sourceDigest: otherDigest,
            candidateRevision: "candidate", permissionRevision: "permission", sourceGeneration: 1)
        let model = GraphSuggestionReviewModel(provider: ReviewProvider(GraphReviewSnapshot(
            identity: identity, sourceTitle: "Journal", source: source, record: record, acceptedEntities: [])))
        await model.reload()
        XCTAssertEqual(model.state, .failed)
        XCTAssertNil(model.snapshot)
    }
}
