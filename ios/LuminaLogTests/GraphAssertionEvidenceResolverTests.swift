import Foundation
import XCTest
@testable import LuminaLog

final class GraphAssertionEvidenceResolverTests: XCTestCase {
    func testLegacyAndRevertedPlaintextCannotReuseOldGeneration() throws {
        let original = try GraphEvidenceSource.make(sourceID: "journal:entry", passages: [.init(id: "body", text: "A")], generation: 1)
        let middle = try GraphEvidenceSource.make(sourceID: "journal:entry", passages: [.init(id: "body", text: "B")], generation: 2)
        let reverted = try GraphEvidenceSource.make(sourceID: "journal:entry", passages: [.init(id: "body", text: "A")], generation: 3)
        let evidence = GraphOwnerEvidence(sourceID: original.sourceID, sourceDigest: original.digest,
                                          assertionID: "fact", excerpt: "A", sourceGeneration: 1)
        XCTAssertNoThrow(try evidence.validateSourceGeneration(original))
        XCTAssertThrowsError(try evidence.validateSourceGeneration(middle))
        XCTAssertEqual(original.digest, reverted.digest)
        XCTAssertThrowsError(try evidence.validateSourceGeneration(reverted))
        let legacyData = Data("{\"sourceID\":\"journal:entry\",\"sourceDigest\":\"legacy\",\"assertionID\":\"fact\",\"excerpt\":\"A\"}".utf8)
        let legacy = try JSONDecoder().decode(GraphOwnerEvidence.self, from: legacyData)
        XCTAssertNil(legacy.sourceGeneration)
        XCTAssertThrowsError(try legacy.validateSourceGeneration(original))
    }

    func testOnlyCitedNonRejectedFactPermitsEvidence() throws {
        let fact = UserFactFixtures.fact("fact-1", evidence: ["entry-1", "call:call-1"])
        XCTAssertNoThrow(try GraphAssertionEvidenceRules.validate(fact, assertionID: "fact-1", sourceID: "journal:entry-1"))
        XCTAssertNoThrow(try GraphAssertionEvidenceRules.validate(fact, assertionID: "fact-1", sourceID: "call:call-1"))
        XCTAssertThrowsError(try GraphAssertionEvidenceRules.validate(fact, assertionID: "different", sourceID: "journal:entry-1"))
        XCTAssertThrowsError(try GraphAssertionEvidenceRules.validate(fact, assertionID: "fact-1", sourceID: "journal:other"))
        XCTAssertThrowsError(try GraphAssertionEvidenceRules.validate(fact, assertionID: "fact-1", sourceID: "chat:call-1"))
        var rejected = fact
        rejected.status = .rejected
        XCTAssertThrowsError(try GraphAssertionEvidenceRules.validate(rejected, assertionID: "fact-1", sourceID: "journal:entry-1"))
    }
}
