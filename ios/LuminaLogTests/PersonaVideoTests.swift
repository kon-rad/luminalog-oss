import XCTest
@testable import LuminaLog

final class PersonaVideoTests: XCTestCase {
    func testSamePCMRateAndOneMinuteLimitAsWeb() {
        var budget = VideoBudget(rate: 12)
        for _ in 0..<5 { XCTAssertEqual(budget.reserve(samples: 288000), 2400) }
        XCTAssertNil(budget.reserve(samples: 1))
        XCTAssertEqual(budget.spent, 12000)
    }

    func testInvalidLengthsAndRounding() {
        var budget = VideoBudget(rate: 12)
        XCTAssertNil(budget.reserve(samples: 0))
        XCTAssertNil(budget.reserve(samples: 288001))
        XCTAssertEqual(budget.reserve(samples: 1), 1)
        XCTAssertEqual(budget.reserve(samples: 24000), 200)
    }

    @MainActor func testNoPortraitMotionOrChargeOnStandardAndReset() {
        let video = PersonaVideo()
        XCTAssertFalse(video.enabled)
        video.confirm(rate: 12)
        XCTAssertTrue(video.enabled)
        video.disable()
        XCTAssertFalse(video.enabled)
        XCTAssertNil(video.frame)
        XCTAssertNil(video.quote)
    }
}
