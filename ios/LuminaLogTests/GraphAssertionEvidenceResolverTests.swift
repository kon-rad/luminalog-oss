import Foundation
import XCTest
@testable import LuminaLog

final class GraphAssertionEvidenceResolverTests: XCTestCase {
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
