import Foundation
import XCTest
@testable import LuminaLog

final class GraphTemporalEligibilityTests: XCTestCase {
    func testHalfOpenValidityAndRejectedSuppression() {
        var fact = UserFactFixtures.fact("one")
        let start = Date(timeIntervalSince1970: 1_000)
        let end = Date(timeIntervalSince1970: 2_000)
        let now = Date(timeIntervalSince1970: 3_000)
        fact.status = .invalidated
        fact.validFrom = start
        fact.validTo = end
        XCTAssertEqual(GraphTemporalEligibility.evaluate(fact, asOf: start.addingTimeInterval(-1), now: now), .ineligible)
        XCTAssertEqual(GraphTemporalEligibility.evaluate(fact, asOf: start, now: now), .eligible)
        XCTAssertEqual(GraphTemporalEligibility.evaluate(fact, asOf: end.addingTimeInterval(-1), now: now), .eligible)
        XCTAssertEqual(GraphTemporalEligibility.evaluate(fact, asOf: end, now: now), .ineligible)
        XCTAssertEqual(GraphTemporalEligibility.evaluate(fact, asOf: nil, now: now), .ineligible)
        fact.status = .rejected
        XCTAssertEqual(GraphTemporalEligibility.evaluate(fact, asOf: start, now: now), .ineligible)
    }

    func testUnknownAndContradictoryDatesDoNotProveHistoricalClaims() {
        var fact = UserFactFixtures.fact("one")
        let now = Date(timeIntervalSince1970: 3_000)
        let past = Date(timeIntervalSince1970: 2_000)
        fact.validFrom = nil
        fact.validTo = nil
        XCTAssertEqual(GraphTemporalEligibility.evaluate(fact, asOf: nil, now: now), .eligible)
        XCTAssertEqual(GraphTemporalEligibility.evaluate(fact, asOf: past, now: now), .uncertain)
        XCTAssertEqual(GraphTemporalEligibility.evaluate(fact, asOf: now.addingTimeInterval(1), now: now), .uncertain)
        fact.status = .invalidated
        fact.validFrom = Date(timeIntervalSince1970: 1_000)
        XCTAssertEqual(GraphTemporalEligibility.evaluate(fact, asOf: past, now: now), .uncertain)
        fact.validTo = Date(timeIntervalSince1970: 500)
        XCTAssertEqual(GraphTemporalEligibility.evaluate(fact, asOf: past, now: now), .uncertain)
    }
}
