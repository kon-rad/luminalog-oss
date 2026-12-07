import Foundation
import CryptoKit
import XCTest
@testable import LuminaLog

private final class OwnerInvalidationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.lock(); value += 1; lock.unlock() }
    func read() -> Int { lock.lock(); defer { lock.unlock() }; return value }
}

final class GraphOwnerObservationTests: XCTestCase {
    func testPublicationRequiresAllConfirmedListenersAndRejectsObservedChanges() throws {
        let gate = GraphOwnerObservationGate()
        XCTAssertNil(gate.currentEpoch())
        gate.observed(0, serverConfirmed: true)
        XCTAssertNil(gate.currentEpoch())
        gate.observed(1, serverConfirmed: true)
        XCTAssertNil(gate.currentEpoch())
        gate.observed(2, serverConfirmed: true)
        let original = try XCTUnwrap(gate.currentEpoch())
        var applied = false
        try gate.withCurrent(original) { applied = true }
        XCTAssertTrue(applied)
        gate.observed(2, serverConfirmed: false)
        XCTAssertThrowsError(try gate.withCurrent(original) { XCTFail("stale snapshot published") })
        XCTAssertNil(gate.currentEpoch())
        gate.observed(2, serverConfirmed: true)
        let fresh = try XCTUnwrap(gate.currentEpoch())
        XCTAssertNotEqual(original, fresh)
        gate.close()
        XCTAssertThrowsError(try gate.withCurrent(fresh) { XCTFail("closed observer published") })
    }

    func testReentrantInvalidationDoesNotDeadlockOrPublishAsCurrent() throws {
        let counter = OwnerInvalidationCounter()
        let gate = GraphOwnerObservationGate { counter.increment() }
        gate.observed(0, serverConfirmed: true)
        gate.observed(1, serverConfirmed: true)
        gate.observed(2, serverConfirmed: true)
        let epoch = try XCTUnwrap(gate.currentEpoch())
        let before = counter.read()
        XCTAssertThrowsError(try gate.withCurrent(epoch) {
            gate.observed(0, serverConfirmed: true)
            XCTAssertEqual(counter.read(), before, "invalidation should be deferred until apply exits")
        }) {
            XCTAssertEqual($0 as? GraphOwnerRepositoryError, .staleSnapshot)
        }
        XCTAssertEqual(counter.read(), before + 1)
    }

    func testSnapshotBudgetRejectsOversizeWithoutTruncating() throws {
        var budget = GraphOwnerSnapshotBudget()
        XCTAssertThrowsError(try budget.accept(ciphertextBytes: 100_001, collectionCount: 1)) {
            XCTAssertEqual($0 as? GraphOwnerRepositoryError, .snapshotTooLarge)
        }
        XCTAssertThrowsError(try budget.accept(ciphertextBytes: 1, collectionCount: 1_001)) {
            XCTAssertEqual($0 as? GraphOwnerRepositoryError, .snapshotTooLarge)
        }
        for index in 1...83 { try budget.accept(ciphertextBytes: 100_000, collectionCount: index) }
        XCTAssertThrowsError(try budget.accept(ciphertextBytes: 100_000, collectionCount: 84)) {
            XCTAssertEqual($0 as? GraphOwnerRepositoryError, .snapshotTooLarge)
        }
    }

    func testOwnerTransactionsRejectCacheAndPendingMetadata() throws {
        XCTAssertNoThrow(try GraphOwnerRepository.requireConfirmedMetadata(isFromCache: false, hasPendingWrites: false))
        XCTAssertThrowsError(try GraphOwnerRepository.requireConfirmedMetadata(isFromCache: true, hasPendingWrites: false)) {
            XCTAssertEqual($0 as? GraphOwnerRepositoryError, .unavailable)
        }
        XCTAssertThrowsError(try GraphOwnerRepository.requireConfirmedMetadata(isFromCache: false, hasPendingWrites: true)) {
            XCTAssertEqual($0 as? GraphOwnerRepositoryError, .unavailable)
        }
    }

    func testEncryptedOwnerRecordIsBoundToOwnerDocumentAndWriteToken() throws {
        let id = UUID(), tag = UUID().uuidString.lowercased()
        let cipher = FieldCipher(key: SymmetricKey(size: .bits256))
        let value = GraphOwnerNote(pageID: id, markdown: "Private owner note")
        let prior = UUID().uuidString.lowercased()
        let record = GraphOwnerValue(version: 3, revision: 7, etag: tag, prior: prior, value: value)
        let json = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
        let context = GraphOwnerRepository.context("owner", "graphOwnerNotes", id)
        let payload = try cipher.sealed(json, "\(context)|\(tag)|\(prior)")
        let data: [String: Any] = ["etag": tag, "prior": prior, "payload": payload]
        let decoded = try GraphOwnerRepository.decode(GraphOwnerNote.self, data: data, cipher: cipher, context: context)
        XCTAssertEqual(decoded.value, value)
        var forged = data
        forged["etag"] = UUID().uuidString.lowercased()
        XCTAssertThrowsError(try GraphOwnerRepository.decode(GraphOwnerNote.self, data: forged, cipher: cipher, context: context))
        var replay = data
        replay["prior"] = UUID().uuidString.lowercased()
        XCTAssertThrowsError(try GraphOwnerRepository.decode(GraphOwnerNote.self, data: replay, cipher: cipher, context: context))
        XCTAssertThrowsError(try GraphOwnerRepository.decode(GraphOwnerNote.self, data: data, cipher: cipher,
            context: GraphOwnerRepository.context("other", "graphOwnerNotes", id)))
        XCTAssertThrowsError(try GraphOwnerRepository.decode(GraphOwnerNote.self, data: data, cipher: cipher,
            context: GraphOwnerRepository.context("owner", "graphOwnerNotes", UUID())))
    }

    func testEndpointEditsAndTombstonesCannotProduceEdges() {
        let a = UUID(), b = UUID(), edge = UUID(), deletedEdge = UUID()
        let identityA = GraphOwnerIdentity(id: a, kind: .person, name: "A", aliases: [])
        let identityB = GraphOwnerIdentity(id: b, kind: .person, name: "B", aliases: [])
        let tag = UUID().uuidString.lowercased()
        let activeA = GraphOwnerEntry(id: a, revision: 1, etag: tag, value: identityA)
        let activeB = GraphOwnerEntry(id: b, revision: 1, etag: tag, value: identityB)
        let relationship = GraphOwnerRelationship(id: edge, subjectID: a, subjectRevision: 1,
            predicate: "knows", objectID: b, objectRevision: 1, evidence: [])
        let activeEdge = GraphOwnerEntry(id: edge, revision: 1, etag: tag, value: relationship)
        let tombstone = GraphOwnerEntry<GraphOwnerRelationship>(id: deletedEdge, revision: 2, etag: tag, value: nil)
        let valid = GraphOwnerRelationshipFilter.filter(identities: [activeA, activeB], relationships: [activeEdge, tombstone])
        XCTAssertEqual(valid.eligible.map(\.id), [edge, deletedEdge])
        XCTAssertTrue(valid.stale.isEmpty)

        let editedB = GraphOwnerEntry(id: b, revision: 2, etag: tag, value: identityB)
        let stale = GraphOwnerRelationshipFilter.filter(identities: [activeA, editedB], relationships: [activeEdge, tombstone])
        XCTAssertEqual(stale.eligible.map(\.id), [deletedEdge])
        XCTAssertEqual(stale.stale, [edge])
        let deletedB = GraphOwnerEntry<GraphOwnerIdentity>(id: b, revision: 2, etag: tag, value: nil)
        let deleted = GraphOwnerRelationshipFilter.filter(identities: [activeA, deletedB], relationships: [activeEdge])
        XCTAssertTrue(deleted.eligible.isEmpty)
        XCTAssertEqual(deleted.stale, [edge])
    }
}
