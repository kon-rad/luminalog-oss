import Foundation
import XCTest
@testable import LuminaLog

final class ScopedKnowledgeGraphRepositoryTests: XCTestCase {
    func testRequiredCitationsDoNotAssumeIndependentSupportAfterDeletion() {
        XCTAssertEqual(GraphRequiredCitationPolicy.decide(required: 2, valid: 2, invalid: false, uncertain: false), .include)
        XCTAssertEqual(GraphRequiredCitationPolicy.decide(required: 2, valid: 1, invalid: true, uncertain: false), .withheld)
        XCTAssertEqual(GraphRequiredCitationPolicy.decide(required: 2, valid: 1, invalid: false, uncertain: true), .uncertain)
        XCTAssertEqual(GraphRequiredCitationPolicy.decide(required: 0, valid: 0, invalid: false, uncertain: false), .withheld)
    }

    func testCanonicalContextCitationsUsePersistedSourcePrefixes() {
        XCTAssertEqual(GraphContextCitation.source(kind: .journal, id: "e"), "journal:e")
        XCTAssertEqual(GraphContextCitation.source(kind: .textChat, id: "c"), "chat:c")
        XCTAssertEqual(GraphContextCitation.source(kind: .voiceCall, id: "v"), "call:v")
        XCTAssertEqual(GraphContextCitation.source(kind: .lifeStory, id: "i"), "lifeStory:i")
    }

    func testSearchCursorBindsNormalizedQueryAndAllFilterFields() throws {
        var filter = KnowledgeGraphFilter()
        let key = try GraphSearchCursor.key(revision: "rev-1", query: " MÁYA ", filter: filter)
        XCTAssertEqual(key, try GraphSearchCursor.key(revision: "rev-1", query: "maya", filter: filter))
        XCTAssertEqual(try GraphSearchCursor.offset("\(key):5", key: key, count: 10), 5)
        XCTAssertThrowsError(try GraphSearchCursor.offset("\(key):-1", key: key, count: 10))
        XCTAssertThrowsError(try GraphSearchCursor.offset("\(key):11", key: key, count: 10))
        XCTAssertNotEqual(key, try GraphSearchCursor.key(revision: "rev-2", query: "maya", filter: filter))
        XCTAssertNotEqual(key, try GraphSearchCursor.key(revision: "rev-1", query: "other", filter: filter))
        filter.kind = "person"
        XCTAssertNotEqual(key, try GraphSearchCursor.key(revision: "rev-1", query: "maya", filter: filter))
        filter.kind = nil
        filter.asOf = Date(timeIntervalSince1970: 100)
        XCTAssertNotEqual(key, try GraphSearchCursor.key(revision: "rev-1", query: "maya", filter: filter))
        filter.asOf = nil
        filter.from = Date(timeIntervalSince1970: 100)
        XCTAssertNotEqual(key, try GraphSearchCursor.key(revision: "rev-1", query: "maya", filter: filter))
        filter.from = nil
        filter.until = Date(timeIntervalSince1970: 100)
        XCTAssertNotEqual(key, try GraphSearchCursor.key(revision: "rev-1", query: "maya", filter: filter))
    }
}

@MainActor
private final class FakeScopedOwnerAccess: GraphScopedOwnerAccess {
    var accountID = "alice"
    var keyGeneration = UUID()
    var epoch: UInt64 = 0
    var identities: [GraphOwnerEntry<GraphOwnerIdentity>] = []
    var relationships: [GraphOwnerEntry<GraphOwnerRelationship>] = []
    var notes: [GraphOwnerEntry<GraphOwnerNote>] = []
    private var callback: (@Sendable () -> Void)?

    func startObserving(_ onInvalidated: @escaping @Sendable () -> Void) throws { callback = onInvalidated }
    func confirmedSnapshot() async throws -> GraphOwnerSnapshot {
        GraphOwnerSnapshot(accountID: accountID, keyGeneration: keyGeneration, revision: "owner-revision",
            identities: identities, relationships: relationships, staleRelationshipIDs: [], notes: notes, observationEpoch: epoch)
    }
    func publish(_ snapshot: GraphOwnerSnapshot, apply: (GraphOwnerSnapshot) throws -> Void) throws {
        guard snapshot.accountID == accountID, snapshot.keyGeneration == keyGeneration,
              snapshot.observationEpoch == epoch else { throw GraphOwnerRepositoryError.staleSnapshot }
        try apply(snapshot)
    }
    func changeNotes() { epoch += 1; callback?() }
    func switchAccount() { accountID = "bob"; keyGeneration = UUID(); epoch += 1; callback?() }
    func close() { epoch += 1; callback?() }
}

@MainActor
private final class FakeScopedSourceObservation: GraphScopedSourceObserving {
    let id = UUID()
    let gate: GraphSourceObservationGate
    init(onInvalidated: @escaping @Sendable () -> Void) {
        gate = GraphSourceObservationGate(count: 1, onInvalidated: onInvalidated)
        gate.observed(0, serverConfirmed: true)
    }
    func currentEpoch() -> UInt64? { gate.currentEpoch() }
    func isCurrent(_ epoch: UInt64) -> Bool { gate.isCurrent(epoch) }
    func withCurrent(_ epoch: UInt64, apply: () throws -> Void) throws { try gate.withCurrent(epoch, apply: apply) }
    func close() { gate.close() }
    func change() { gate.observed(0, serverConfirmed: true) }
}

@MainActor
private final class FakeSourceHolder { var current: FakeScopedSourceObservation? }

@MainActor
private final class FakeScopedEvidenceResolver: GraphScopedEvidenceResolving {
    var outcome: Result<GraphVerifiedAssertionEvidence, Error>
    let accountID: String
    let keyGeneration: UUID
    init(_ outcome: Result<GraphVerifiedAssertionEvidence, Error>, accountID: String, keyGeneration: UUID) {
        self.outcome = outcome; self.accountID = accountID; self.keyGeneration = keyGeneration
    }
    func resolve(_ evidence: GraphOwnerEvidence) async throws -> GraphVerifiedAssertionEvidence { try outcome.get() }
}

@MainActor
extension ScopedKnowledgeGraphRepositoryTests {
    private struct Fixture {
        let repository: ScopedKnowledgeGraphRepository
        let owner: FakeScopedOwnerAccess
        let source: FakeSourceHolder
        let resolver: FakeScopedEvidenceResolver
        let now: Date
    }

    private func makeFixture(validFrom: Date? = Date(timeIntervalSince1970: 1_000), clock: (() -> Date)? = nil) throws -> Fixture {
        let now = Date(timeIntervalSince1970: 3_000)
        let owner = FakeScopedOwnerAccess()
        let a = UUID(), b = UUID(), relationshipID = UUID()
        let alice = GraphOwnerIdentity(id: a, kind: .person, name: "Maya", aliases: [])
        let project = GraphOwnerIdentity(id: b, kind: .project, name: "Garden", aliases: [])
        owner.identities = [.init(id: a, revision: 1, etag: "a", value: alice), .init(id: b, revision: 1, etag: "b", value: project)]
        let source = try GraphEvidenceSource.make(sourceID: "journal:entry", passages: [.init(id: "body", text: "Maya started Garden")], generation: 1)
        let citation = GraphOwnerEvidence(sourceID: source.sourceID, sourceDigest: source.digest, assertionID: "fact", excerpt: "Maya started Garden", sourceGeneration: 1)
        let relation = GraphOwnerRelationship(id: relationshipID, subjectID: a, subjectRevision: 1,
            predicate: "started", objectID: b, objectRevision: 1, evidence: [citation])
        owner.relationships = [.init(id: relationshipID, revision: 1, etag: "r", value: relation)]
        var fact = UserFactFixtures.fact("fact", evidence: ["entry"])
        fact.validFrom = validFrom
        fact.validTo = nil
        fact.status = .active
        let resolver = FakeScopedEvidenceResolver(.success(GraphVerifiedAssertionEvidence(assertion: fact, source: source)),
                                                  accountID: owner.accountID, keyGeneration: owner.keyGeneration)
        let holder = FakeSourceHolder()
        let repository = try ScopedKnowledgeGraphRepository(ownerAccess: owner, resolver: resolver,
            sourceFactory: { _, _, invalidated in
                let observation = FakeScopedSourceObservation(onInvalidated: invalidated)
                holder.current = observation
                return observation
            }, now: clock ?? { now })
        return Fixture(repository: repository, owner: owner, source: holder, resolver: resolver, now: now)
    }
}

@MainActor
extension ScopedKnowledgeGraphRepositoryTests {
    func testDeletedSourceBeforeApplyRevokesProjectionAndLaterOmitsEdge() async throws {
        let fixture = try makeFixture()
        var first: KnowledgeGraphSnapshot?
        try await fixture.repository.publishOverview(filter: .init(), limit: 80) { first = $0; _ = $1 }
        XCTAssertEqual(first?.edges.count, 1)
        let source = try XCTUnwrap(fixture.source.current)
        fixture.repository.testBeforeNextPublish { source.change() }
        var applied = false
        do {
            try await fixture.repository.publishOverview(filter: .init(), limit: 80) { _, _ in applied = true }
            XCTFail("source change between projection and apply must fail")
        } catch { }
        XCTAssertFalse(applied)
        fixture.resolver.outcome = .failure(GraphEvidenceError.missingSource)
        var afterDeletion: KnowledgeGraphSnapshot?
        try await fixture.repository.publishOverview(filter: .init(), limit: 80) { afterDeletion = $0; _ = $1 }
        XCTAssertTrue(try XCTUnwrap(afterDeletion).edges.isEmpty)
    }

    func testAccountSwitchAndPermissionFailureDoNotPublish() async throws {
        let fixture = try makeFixture()
        var initial: KnowledgeGraphSnapshot?
        try await fixture.repository.publishOverview(filter: .init(), limit: 80) { initial = $0; _ = $1 }
        XCTAssertEqual(initial?.scope.accountID, "alice")
        fixture.repository.testBeforeNextPublish { fixture.owner.switchAccount() }
        var applied = false
        do {
            try await fixture.repository.publishOverview(filter: .init(), limit: 80) { _, _ in applied = true }
            XCTFail("account switch must revoke the captured scope")
        } catch { }
        XCTAssertFalse(applied)

        let mismatched = try makeFixture()
        mismatched.owner.switchAccount()
        do {
            try await mismatched.repository.publishOverview(filter: .init(), limit: 80) { _, _ in applied = true }
            XCTFail("owner snapshot and evidence resolver must have the same account and key generation")
        } catch { }
        XCTAssertFalse(applied)

        let another = try makeFixture()
        another.resolver.outcome = .failure(NSError(domain: "fixture-permission-denied", code: 1))
        do {
            try await another.repository.publishOverview(filter: .init(), limit: 80) { _, _ in applied = true }
            XCTFail("permission failure must not produce an empty graph")
        } catch { }
        XCTAssertFalse(applied)
    }

    func testIncorrectResolverSourceCannotBecomeAnEdge() async throws {
        let fixture = try makeFixture()
        let wrongSource = try GraphEvidenceSource.make(sourceID: "journal:other", passages: [.init(id: "body", text: "Maya started Garden")], generation: 1)
        let fact = UserFactFixtures.fact("fact", evidence: ["entry"])
        fixture.resolver.outcome = .success(GraphVerifiedAssertionEvidence(assertion: fact, source: wrongSource))
        var graph: KnowledgeGraphSnapshot?
        try await fixture.repository.publishOverview(filter: .init(), limit: 80) { graph = $0; _ = $1 }
        XCTAssertTrue(try XCTUnwrap(graph).edges.isEmpty)
    }

    func testRecordedDateFiltersRequireBoundPassageAndPreserveLegacyUncertainty() async throws {
        let fixture = try makeFixture()
        var filter = KnowledgeGraphFilter()
        filter.from = Date(timeIntervalSince1970: 1_500)
        filter.until = Date(timeIntervalSince1970: 2_500)
        var graph: KnowledgeGraphSnapshot?
        try await fixture.repository.publishOverview(filter: filter, limit: 80) { graph = $0; _ = $1 }
        XCTAssertEqual(graph?.uncertainRelationshipCount, 1)
        XCTAssertEqual(graph?.evidenceDateFilterAvailable, false)
        let entry = try XCTUnwrap(fixture.owner.relationships.first)
        let old = try XCTUnwrap(entry.value)
        let source = try GraphEvidenceSource.make(sourceID: "journal:entry", passages: [
            .init(id: "body", text: "Maya started Garden", recordedAt: Date(timeIntervalSince1970: 2_000),
                  recordedTimestamp: .init(seconds: 2_000, nanoseconds: 0))], generation: 1)
        var evidence = try XCTUnwrap(old.evidence.first)
        evidence.recordedPassageID = "body"
        evidence.recordedPassageDigest = try XCTUnwrap(source.recordedPassageDigest(id: "body"))
        let relation = GraphOwnerRelationship(id: old.id, subjectID: old.subjectID, subjectRevision: old.subjectRevision,
            predicate: old.predicate, objectID: old.objectID, objectRevision: old.objectRevision, evidence: [evidence])
        fixture.owner.relationships = [.init(id: entry.id, revision: entry.revision, etag: entry.etag, value: relation)]
        let resolved = try fixture.resolver.outcome.get()
        fixture.resolver.outcome = .success(.init(assertion: resolved.assertion, source: source))
        try await fixture.repository.publishOverview(filter: filter, limit: 80) { graph = $0; _ = $1 }
        XCTAssertEqual(graph?.edges.count, 1)
        XCTAssertEqual(graph?.evidenceDateFilterAvailable, true)
        filter.until = Date(timeIntervalSince1970: 2_000)
        try await fixture.repository.publishOverview(filter: filter, limit: 80) { graph = $0; _ = $1 }
        XCTAssertEqual(graph?.edges.count, 0)
        // This exact source time is 1 ns below the lower bound, even though
        // Foundation Date rounds it to the same displayed instant.
        let justBefore = GraphEvidenceTimestamp(seconds: 1_999, nanoseconds: 999_999_999)
        XCTAssertEqual(justBefore.date, Date(timeIntervalSince1970: 2_000))
        let roundedSource = try GraphEvidenceSource.make(sourceID: "journal:entry", passages: [
            .init(id: "body", text: "Maya started Garden", recordedAt: justBefore.date, recordedTimestamp: justBefore)], generation: 1)
        evidence.recordedPassageDigest = try XCTUnwrap(roundedSource.recordedPassageDigest(id: "body"))
        let roundedRelation = GraphOwnerRelationship(id: old.id, subjectID: old.subjectID, subjectRevision: old.subjectRevision,
            predicate: old.predicate, objectID: old.objectID, objectRevision: old.objectRevision, evidence: [evidence])
        fixture.owner.relationships = [.init(id: entry.id, revision: entry.revision, etag: entry.etag, value: roundedRelation)]
        fixture.resolver.outcome = .success(.init(assertion: resolved.assertion, source: roundedSource))
        filter.from = Date(timeIntervalSince1970: 2_000)
        filter.until = Date(timeIntervalSince1970: 2_500)
        try await fixture.repository.publishOverview(filter: filter, limit: 80) { graph = $0; _ = $1 }
        XCTAssertEqual(graph?.edges.count, 0)
        fixture.repository.stop()
    }

    func testFullSourceBudgetChargesEveryRepeatedCitation() throws {
        let text = String(repeating: "x", count: 3 * 1_024 * 1_024)
        let source = try GraphEvidenceSource.make(sourceID: "journal:one", passages: [.init(id: "body", text: text)])
        var budget = GraphFullSourceBudget()
        try budget.include(source)
        try budget.include(source)
        XCTAssertThrowsError(try budget.include(source))
    }

    func testRecordedDateOrderingUsesExactBinaryDateBoundaries() throws {
        let epoch: Int64 = 978_307_200
        let positive = Date(timeIntervalSinceReferenceDate: 8.500000000000001e-8)
        XCTAssertTrue(try GraphRecordedDateOrdering.isBefore(.init(seconds: epoch, nanoseconds: 85), boundary: positive))
        XCTAssertFalse(try GraphRecordedDateOrdering.isBefore(.init(seconds: epoch, nanoseconds: 86), boundary: positive))
        let negative = Date(timeIntervalSinceReferenceDate: -8.500000000000001e-8)
        XCTAssertTrue(try GraphRecordedDateOrdering.isBefore(.init(seconds: epoch - 1, nanoseconds: 999_999_914), boundary: negative))
        XCTAssertFalse(try GraphRecordedDateOrdering.isBefore(.init(seconds: epoch - 1, nanoseconds: 999_999_915), boundary: negative))
        let negativeBelowInteger = Date(timeIntervalSinceReferenceDate: -1.0000000000000002)
        XCTAssertTrue(try GraphRecordedDateOrdering.isBefore(.init(seconds: epoch - 2, nanoseconds: 999_999_999), boundary: negativeBelowInteger))
        XCTAssertFalse(try GraphRecordedDateOrdering.isBefore(.init(seconds: epoch - 1, nanoseconds: 0), boundary: negativeBelowInteger))
        let exact = Date(timeIntervalSinceReferenceDate: 0)
        XCTAssertTrue(try GraphRecordedDateOrdering.isBefore(.init(seconds: epoch - 1, nanoseconds: 999_999_999), boundary: exact))
        XCTAssertFalse(try GraphRecordedDateOrdering.isBefore(.init(seconds: epoch, nanoseconds: 0), boundary: exact))
    }

    func testTemporalDeadlineUsesClockAtScheduling() {
        let boundary = Date(timeIntervalSince1970: 3_100)
        XCTAssertEqual(GraphTemporalDeadline.delay(until: boundary, now: Date(timeIntervalSince1970: 3_090)), 10)
        XCTAssertEqual(GraphTemporalDeadline.delay(until: boundary, now: Date(timeIntervalSince1970: 3_101)), 0)
    }

    func testCrossingBoundaryDuringWikiApplySynchronouslyClearsState() async throws {
        var instant = Date(timeIntervalSince1970: 3_000)
        let fixture = try makeFixture(clock: { instant })
        let resolved = try fixture.resolver.outcome.get()
        var fact = resolved.assertion
        fact.validTo = Date(timeIntervalSince1970: 3_100)
        fixture.resolver.outcome = .success(.init(assertion: fact, source: resolved.source))
        var grounding: GraphWikiGrounding?
        try await fixture.repository.publishWikiGrounding { grounding = $0 }
        let revision = try XCTUnwrap(grounding).revision
        var visible = false
        let observation = fixture.repository.observeInvalidation { visible = false }
        XCTAssertThrowsError(try fixture.repository.withCurrentWikiGrounding(revision: revision) {
            visible = true
            instant = Date(timeIntervalSince1970: 3_100)
        })
        XCTAssertFalse(visible)
        observation.cancel()
        fixture.repository.stop()
    }

    func testTemporalBoundaryRevokesWikiAndPublicationBeforeApply() async throws {
        var instant = Date(timeIntervalSince1970: 3_000)
        let fixture = try makeFixture(clock: { instant })
        let resolved = try fixture.resolver.outcome.get()
        var fact = resolved.assertion
        fact.validTo = Date(timeIntervalSince1970: 3_100)
        fixture.resolver.outcome = .success(.init(assertion: fact, source: resolved.source))
        var grounding: GraphWikiGrounding?
        try await fixture.repository.publishWikiGrounding { grounding = $0 }
        let revision = try XCTUnwrap(grounding).revision
        var applied = false
        fixture.repository.testBeforeNextPublish { instant = Date(timeIntervalSince1970: 3_100) }
        XCTAssertThrowsError(try fixture.repository.withCurrentWikiGrounding(revision: revision) { applied = true })
        XCTAssertFalse(applied)
        instant = Date(timeIntervalSince1970: 2_999)
        XCTAssertThrowsError(try fixture.repository.validateWikiGrounding(revision: revision))
        fixture.repository.stop()
    }

    func testWikiGroundingPreservesCitationAndRejectsInvalidatedEpoch() async throws {
        let fixture = try makeFixture()
        var grounding: GraphWikiGrounding?
        try await fixture.repository.publishWikiGrounding { grounding = $0 }
        let value = try XCTUnwrap(grounding)
        XCTAssertEqual(value.identities.count, 2)
        let citation = try XCTUnwrap(value.relationships.first?.citations.first)
        XCTAssertEqual(citation.evidence.sourceID, "journal:entry")
        XCTAssertEqual(citation.evidence.excerpt, "Maya started Garden")
        XCTAssertEqual(citation.assertion.id, "fact")
        XCTAssertNil(citation.source)
        var full: GraphWikiGrounding?
        try await fixture.repository.publishWikiGrounding(includeFullSources: true) { full = $0 }
        let sourceBody = try XCTUnwrap(full?.relationships.first?.citations.first?.source)
        XCTAssertEqual(sourceBody.sourceID, citation.evidence.sourceID)
        XCTAssertEqual(sourceBody.digest, citation.evidence.sourceDigest)
        XCTAssertEqual(sourceBody.passages.map(\.text), ["Maya started Garden"])
        XCTAssertTrue(fixture.repository.testHasWikiProjection)
        XCTAssertFalse(fixture.repository.testCachedWikiHasFullSourceBodies)
        XCTAssertNoThrow(try fixture.repository.validateWikiGrounding(revision: value.revision))
        try XCTUnwrap(fixture.source.current).change()
        XCTAssertFalse(fixture.repository.testHasWikiProjection)
        XCTAssertThrowsError(try fixture.repository.validateWikiGrounding(revision: value.revision))
    }

    func testUnknownTemporalEvidenceAndContextByteBudget() async throws {
        let fixture = try makeFixture(validFrom: nil)
        var filter = KnowledgeGraphFilter()
        filter.asOf = Date(timeIntervalSince1970: 2_000)
        var historical: KnowledgeGraphSnapshot?
        try await fixture.repository.publishOverview(filter: filter, limit: 80) { historical = $0; _ = $1 }
        XCTAssertEqual(historical?.uncertainRelationshipCount, 1)
        XCTAssertTrue(try XCTUnwrap(historical).edges.isEmpty)
        var tiny: GraphConversationContext?
        try await fixture.repository.publishContext(query: "Maya", asOf: nil, maxBytes: 8) { tiny = $0 }
        XCTAssertNil(tiny)
        var context: GraphConversationContext?
        try await fixture.repository.publishContext(query: "Maya", asOf: nil, maxBytes: 512) { context = $0 }
        let value = try XCTUnwrap(context)
        XCTAssertLessThanOrEqual(value.text.utf8.count, 512)
        XCTAssertTrue(value.text.contains("journal:entry"))
        XCTAssertTrue(value.text.contains("Maya started Garden"))
    }
}

@MainActor
extension ScopedKnowledgeGraphRepositoryTests {
    func testGroundedWikiIncludesObservedNoteAndInvalidatesExportAfterChange() async throws {
        let fixture = try makeFixture()
        let pageID = try XCTUnwrap(fixture.owner.identities.first?.id)
        fixture.owner.notes = [.init(id: pageID, revision: 1, etag: "n1",
            value: GraphOwnerNote(pageID: pageID, markdown: "My private note"))]
        let provider = GroundedPersonalWikiProvider(graph: fixture.repository)
        var invalidated = false
        let observation = provider.observeInvalidation { invalidated = true }
        var captured: PersonalWikiSnapshot?
        try await provider.publishSnapshot(includeFullSources: false) { captured = $0 }
        let snapshot = try XCTUnwrap(captured)
        XCTAssertTrue(try PersonalWikiCompiler().compile(snapshot).contains { $0.markdown.contains("My private note") })
        XCTAssertTrue(snapshot.sources.contains { $0.excerpt == "Maya started Garden" })
        XCTAssertTrue(snapshot.sources.allSatisfy { $0.fullText == nil })
        try provider.withCurrent(snapshot.identity) {}
        fixture.owner.notes = [.init(id: pageID, revision: 2, etag: "n2", value: nil)]
        fixture.owner.changeNotes()
        XCTAssertTrue(invalidated)
        XCTAssertThrowsError(try provider.withCurrent(snapshot.identity) {})
        observation.cancel()
    }
    func testGroundedWikiRejectsInvalidationBeforeApply() async throws {
        let fixture = try makeFixture()
        let provider = GroundedPersonalWikiProvider(graph: fixture.repository)
        try await provider.publishSnapshot(includeFullSources: false) { _ in }
        let source = try XCTUnwrap(fixture.source.current)
        fixture.repository.testBeforeNextPublish { source.change() }
        var applied = false
        do {
            try await provider.publishSnapshot(includeFullSources: false) { _ in applied = true }
            XCTFail("Invalidated grounding reached the UI")
        } catch { }
        XCTAssertFalse(applied)
    }

    func testWikiShareRejectsSourceChangeBeforePayloadApply() async throws {
        let fixture = try makeFixture()
        // Establish the source listener before the view model subscribes. Its
        // initial confirmed callback invalidates any already-running reload.
        try await fixture.repository.publishWikiGrounding { _ in }
        let model = PersonalWikiViewModel(provider: GroundedPersonalWikiProvider(graph: fixture.repository))
        await model.reload()
        let snapshot = try XCTUnwrap(model.snapshot)
        let page = try XCTUnwrap(snapshot.pages.first)
        let source = try XCTUnwrap(fixture.source.current)
        fixture.repository.testBeforeNextPublish { source.change() }
        var applied = false
        XCTAssertThrowsError(try model.publishStandaloneMarkdown(pageID: page.entityID, identity: snapshot.identity) { _ in
            applied = true
        })
        XCTAssertFalse(applied)
    }

    func testConversationContextMatchesEntityAliasAndRespectsCharacterCap() async throws {
        let key = DevFlags.graphConversationContextKey
        let previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        DevFlags.graphConversationContext = true

        let fixture = try makeFixture()
        let firstID = try XCTUnwrap(fixture.owner.identities.first?.id)
        let aliased = GraphOwnerIdentity(id: firstID, kind: .person, name: "Maya", aliases: ["Mimi"])
        fixture.owner.identities[0] = .init(id: firstID, revision: 1, etag: "a", value: aliased)

        let direct = await fixture.repository.conversationContext(for: "What is Maya working on?", asOf: fixture.now, maxCharacters: 1_600)
        let directText = try XCTUnwrap(direct)
        XCTAssertTrue(directText.contains("Maya started Garden"))
        XCTAssertTrue(directText.contains("journal:entry"))
        XCTAssertLessThanOrEqual(directText.count, 1_600)

        let byAlias = await fixture.repository.conversationContext(for: "Tell me about Mimi", asOf: fixture.now, maxCharacters: 1_600)
        XCTAssertTrue(try XCTUnwrap(byAlias).contains("Maya started Garden"))

        let opening = await fixture.repository.conversationContext(for: nil, asOf: fixture.now, maxCharacters: 1_600)
        let openingText = try XCTUnwrap(opening)
        XCTAssertTrue(openingText.contains("Entities:"))
        XCTAssertTrue(openingText.contains("Maya started Garden"))

        let capped = await fixture.repository.conversationContext(for: "Maya", asOf: fixture.now, maxCharacters: 48)
        let cappedText = try XCTUnwrap(capped)
        XCTAssertLessThanOrEqual(cappedText.count, 48)

        let tiny = await fixture.repository.conversationContext(for: "Maya", asOf: fixture.now, maxCharacters: 8)
        XCTAssertNil(tiny)

        fixture.repository.stop()
    }

    func testConversationContextReturnsNilOnAliasMiss() async throws {
        let key = DevFlags.graphConversationContextKey
        let previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        DevFlags.graphConversationContext = true

        let fixture = try makeFixture()
        let miss = await fixture.repository.conversationContext(for: "Tell me about Zeppelin", asOf: fixture.now, maxCharacters: 1_600)
        XCTAssertNil(miss)
        fixture.repository.stop()
    }

    func testConversationContextReturnsNilWhenRollbackFlagDisabled() async throws {
        let key = DevFlags.graphConversationContextKey
        let previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        DevFlags.graphConversationContext = false

        let fixture = try makeFixture()
        let result = await fixture.repository.conversationContext(for: "Maya", asOf: fixture.now, maxCharacters: 1_600)
        XCTAssertNil(result)
        let opening = await fixture.repository.conversationContext(for: nil, asOf: fixture.now, maxCharacters: 1_600)
        XCTAssertNil(opening)
        fixture.repository.stop()
    }

    func testConversationContextReturnsNilWhenLockedOrAccountChanged() async throws {
        let key = DevFlags.graphConversationContextKey
        let previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        DevFlags.graphConversationContext = true

        let switched = try makeFixture()
        switched.repository.testBeforeNextPublish { switched.owner.switchAccount() }
        let afterSwitch = await switched.repository.conversationContext(for: "Maya", asOf: switched.now, maxCharacters: 1_600)
        XCTAssertNil(afterSwitch)
        switched.repository.stop()

        let locked = try makeFixture()
        locked.repository.stop()
        let afterStop = await locked.repository.conversationContext(for: "Maya", asOf: locked.now, maxCharacters: 1_600)
        XCTAssertNil(afterStop)
    }

    func testConversationContextHistoricalQueryIncludesDatedInvalidatedAssertion() async throws {
        let key = DevFlags.graphConversationContextKey
        let previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        DevFlags.graphConversationContext = true

        let fixture = try makeFixture()
        let resolved = try fixture.resolver.outcome.get()
        var historicalFact = resolved.assertion
        historicalFact.status = .invalidated
        historicalFact.validFrom = Date(timeIntervalSince1970: 1_000)
        historicalFact.validTo = Date(timeIntervalSince1970: 2_000)
        fixture.resolver.outcome = .success(.init(assertion: historicalFact, source: resolved.source))

        let activeOnly = await fixture.repository.conversationContext(for: "Tell me about Maya", asOf: fixture.now, maxCharacters: 1_600)
        XCTAssertNil(activeOnly)

        let historical = await fixture.repository.conversationContext(for: "Why did Maya pause Garden?", asOf: fixture.now, maxCharacters: 1_600)
        let historicalText = try XCTUnwrap(historical)
        XCTAssertTrue(historicalText.contains("Maya started Garden"))
        XCTAssertTrue(historicalText.contains("(historical)"))
        fixture.repository.stop()
    }

}
