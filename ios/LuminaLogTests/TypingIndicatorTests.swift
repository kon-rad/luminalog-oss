import XCTest
@testable import LuminaLog

final class TypingIndicatorTests: XCTestCase {
    func testPulseStaysInsideZeroToOne() {
        for index in 0..<3 {
            for step in 0..<400 {
                let phase = TypingIndicator.phase(at: Double(step) * 0.01, index: index)
                XCTAssertGreaterThanOrEqual(phase, 0)
                XCTAssertLessThanOrEqual(phase, 1)
            }
        }
    }

    func testDotsPulseOutOfStep() {
        let first = TypingIndicator.phase(at: 0.3, index: 0)
        let second = TypingIndicator.phase(at: 0.3, index: 1)
        XCTAssertNotEqual(first, second, accuracy: 0.01)
    }
}
