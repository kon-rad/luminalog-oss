import FirebaseFirestore
import XCTest
@testable import LuminaLog

final class ServerReadGateTests: XCTestCase {

    private final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_000_000)
    }

    func testFirstReadGoesToTheServerAndLaterOnesUseTheCacheUntilTheWindowEnds() {
        let clock = Clock()
        let gate = ServerReadGate(now: { clock.now })

        XCTAssertEqual(gate.source(for: "journals:u"), .default)
        gate.confirm("journals:u")
        XCTAssertEqual(gate.source(for: "journals:u"), .cache)

        clock.now += ServerReadGate.collectionWindow - 1
        XCTAssertEqual(gate.source(for: "journals:u"), .cache)
        clock.now += 2
        XCTAssertEqual(gate.source(for: "journals:u"), .default)
    }

    func testAReadThatNeverReachedTheServerDoesNotOpenTheWindow() {
        let gate = ServerReadGate()
        _ = gate.source(for: "chats:u")
        XCTAssertFalse(gate.isFresh("chats:u"))
    }

    func testKeysAreIndependentPerAccountAndCollection() {
        let gate = ServerReadGate()
        gate.confirm("journals:a")
        XCTAssertTrue(gate.isFresh("journals:a"))
        XCTAssertFalse(gate.isFresh("journals:b"))
        XCTAssertFalse(gate.isFresh("chats:a"))
    }

    func testMessagesUseTheirOwnLongerWindow() {
        let clock = Clock()
        let gate = ServerReadGate(now: { clock.now })
        gate.confirm("messages:u:c")
        clock.now += ServerReadGate.collectionWindow + 60
        XCTAssertEqual(gate.source(for: "messages:u:c", window: ServerReadGate.messagesWindow), .cache)
        XCTAssertEqual(gate.source(for: "messages:u:c"), .default)
    }

    func testResetForgetsEverything() {
        let gate = ServerReadGate()
        gate.confirm("journals:u")
        gate.reset()
        XCTAssertFalse(gate.isFresh("journals:u"))
    }
}
