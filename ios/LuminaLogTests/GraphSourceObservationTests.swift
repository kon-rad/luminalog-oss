import XCTest
@testable import LuminaLog

final class GraphSourceObservationTests: XCTestCase {
    func testEverySourceMustBeConfirmedAndAnyChangeRevokesTheEpoch() throws {
        let gate = GraphSourceObservationGate(count: 2)
        XCTAssertNil(gate.currentEpoch())
        gate.observed(0, serverConfirmed: true)
        XCTAssertNil(gate.currentEpoch())
        gate.observed(1, serverConfirmed: true)
        let first = try XCTUnwrap(gate.currentEpoch())
        XCTAssertTrue(gate.isCurrent(first))
        gate.observed(0, serverConfirmed: false)
        XCTAssertNil(gate.currentEpoch())
        XCTAssertFalse(gate.isCurrent(first))
        XCTAssertThrowsError(try gate.withCurrent(first) { true })
        gate.observed(0, serverConfirmed: true)
        let second = try XCTUnwrap(gate.currentEpoch())
        XCTAssertNotEqual(first, second)
        gate.close()
        XCTAssertNil(gate.currentEpoch())
        XCTAssertThrowsError(try gate.withCurrent(second) { true })
    }

    func testEmptyObservationHasAnEpochUntilClosed() throws {
        let gate = GraphSourceObservationGate(count: 0)
        let epoch = try XCTUnwrap(gate.currentEpoch())
        XCTAssertTrue(try gate.withCurrent(epoch) { true })
        gate.close()
        XCTAssertNil(gate.currentEpoch())
    }

    func testReentrantChangeDuringPublicationFailsWithoutDeadlocking() throws {
        let gate = GraphSourceObservationGate(count: 1)
        gate.observed(0, serverConfirmed: true)
        let epoch = try XCTUnwrap(gate.currentEpoch())
        XCTAssertThrowsError(try gate.withCurrent(epoch) {
            gate.observed(0, serverConfirmed: true)
        })
        XCTAssertFalse(gate.isCurrent(epoch))
    }

    func testSourceDeletionAfterProjectionBeforeApplyCannotPublish() throws {
        let owner = GraphOwnerObservationGate()
        owner.observed(0, serverConfirmed: true)
        owner.observed(1, serverConfirmed: true)
        owner.observed(2, serverConfirmed: true)
        let source = GraphSourceObservationGate(count: 1)
        source.observed(0, serverConfirmed: true)
        let ownerEpoch = try XCTUnwrap(owner.currentEpoch())
        let sourceEpoch = try XCTUnwrap(source.currentEpoch())
        // Simulates a deleted/changed source arriving after asynchronous reads
        // completed but immediately before the synchronous UI apply.
        source.observed(0, serverConfirmed: true)
        var applied = false
        XCTAssertThrowsError(try owner.withCurrent(ownerEpoch) {
            try source.withCurrent(sourceEpoch) { applied = true }
        })
        XCTAssertFalse(applied)
    }

    func testAccountInvalidationBeforeApplyCannotPublish() throws {
        let owner = GraphOwnerObservationGate()
        owner.observed(0, serverConfirmed: true)
        owner.observed(1, serverConfirmed: true)
        owner.observed(2, serverConfirmed: true)
        let source = GraphSourceObservationGate(count: 0)
        let ownerEpoch = try XCTUnwrap(owner.currentEpoch())
        let sourceEpoch = try XCTUnwrap(source.currentEpoch())
        owner.close()
        var applied = false
        XCTAssertThrowsError(try owner.withCurrent(ownerEpoch) {
            try source.withCurrent(sourceEpoch) { applied = true }
        })
        XCTAssertFalse(applied)
    }
}
