import Foundation
import UIKit
import XCTest
@testable import LuminaLog

@MainActor
private final class LifecycleObservation: KnowledgeGraphInvalidationObservation {
    func cancel() {}
}

@MainActor
private final class LifecycleGraphRepository: KnowledgeGraphRepository {
    func observeInvalidation(_ handler: @escaping @MainActor () -> Void) -> any KnowledgeGraphInvalidationObservation { LifecycleObservation() }
    func publishOverview(filter: KnowledgeGraphFilter, limit: Int,
                         apply: @MainActor (KnowledgeGraphSnapshot, KnowledgeGraphKinds) throws -> Void) async throws { throw KnowledgeGraphAvailabilityError.indexing }
    func publishSearch(query: String, filter: KnowledgeGraphFilter, cursor: String?, limit: Int,
                       apply: @MainActor (KnowledgeGraphEntityPage) throws -> Void) async throws { throw KnowledgeGraphAvailabilityError.indexing }
    func publishNeighborhood(entityID: String, filter: KnowledgeGraphFilter, limit: Int,
                             apply: @MainActor (KnowledgeGraphSnapshot) throws -> Void) async throws { throw KnowledgeGraphAvailabilityError.indexing }
    func publishEvidence(edgeID: String, filter: KnowledgeGraphFilter,
                         apply: @MainActor (KnowledgeGraphEvidenceResult) throws -> Void) async throws { throw KnowledgeGraphAvailabilityError.indexing }
}

@MainActor
final class GraphSessionLifecycleTests: XCTestCase {
    func testReleaseGateDisabledNeverConstructsReaderOrTouchesScope() {
        var factoryCalls = 0
        var scopeReads = 0
        let lifecycle = GraphSessionLifecycle(isEnabled: { false }, currentScope: { scopeReads += 1; return nil },
            makeResource: { _ in factoryCalls += 1; return GraphSessionResource(repository: LifecycleGraphRepository(), stop: {}) },
            onChange: { _ in }, notifications: NotificationCenter())
        lifecycle.startIfAllowed(accountID: "alice")
        XCTAssertTrue(KnowledgeGraphReleaseGate.enabled)
        XCTAssertEqual(factoryCalls, 0)
        XCTAssertEqual(scopeReads, 0)
    }

    func testReleaseGatesAndRollbackFlagDefaults() {
        XCTAssertTrue(KnowledgeGraphReleaseGate.enabled)
        XCTAssertTrue(DevFlags.graphCandidateReleaseReady)
        let key = DevFlags.graphConversationContextKey
        let previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        UserDefaults.standard.removeObject(forKey: key)
        XCTAssertTrue(DevFlags.graphConversationContext)
        DevFlags.graphConversationContext = false
        XCTAssertFalse(DevFlags.graphConversationContext)
        DevFlags.graphConversationContext = true
        XCTAssertTrue(DevFlags.graphConversationContext)
    }

    func testKeyGenerationRotationReopensResourceCleanly() {
        let center = NotificationCenter()
        let gen1 = UUID()
        let gen2 = UUID()
        var current: KnowledgeGraphScope? = KnowledgeGraphScope(accountID: "alice", keyGeneration: gen1)
        var openedGenerations: [UUID] = []
        var closedGenerations: [UUID] = []
        var published: [Bool] = []
        let lifecycle = GraphSessionLifecycle(
            isEnabled: { true },
            currentScope: { current },
            makeResource: { scope in
                openedGenerations.append(scope.keyGeneration)
                return GraphSessionResource(repository: LifecycleGraphRepository(), stop: {
                    closedGenerations.append(scope.keyGeneration)
                })
            },
            onChange: { published.append($0 != nil) },
            notifications: center
        )
        lifecycle.startIfAllowed(accountID: "alice")
        XCTAssertEqual(openedGenerations, [gen1])
        XCTAssertEqual(closedGenerations, [])

        current = KnowledgeGraphScope(accountID: "alice", keyGeneration: gen2)
        lifecycle.accountChanged("alice")
        XCTAssertEqual(openedGenerations, [gen1, gen2])
        XCTAssertEqual(closedGenerations, [gen1])
        XCTAssertEqual(published.last, true)

        center.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        XCTAssertEqual(closedGenerations, [gen1, gen2])
        XCTAssertEqual(published.last, false)
    }

    func testLockStopsSynchronouslyAndUnlockRestartsOnlyPreviouslyUnlockedAccount() {
        let center = NotificationCenter()
        let alice = KnowledgeGraphScope(accountID: "alice", keyGeneration: UUID())
        var current: KnowledgeGraphScope? = alice
        var creates = 0
        var stops = 0
        var visible = false
        let lifecycle = GraphSessionLifecycle(isEnabled: { true }, currentScope: { current },
            makeResource: { _ in
                creates += 1
                return GraphSessionResource(repository: LifecycleGraphRepository(), stop: { stops += 1 })
            }, onChange: { visible = $0 != nil }, notifications: center)
        lifecycle.startIfAllowed(accountID: "alice")
        XCTAssertTrue(visible)
        XCTAssertEqual(creates, 1)
        current = nil
        center.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        XCTAssertFalse(visible)
        XCTAssertEqual(stops, 1)
        lifecycle.accountChanged("alice") // duplicate auth event during lock
        current = alice
        center.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        XCTAssertTrue(visible)
        XCTAssertEqual(creates, 2)
        lifecycle.stop()
        XCTAssertFalse(visible)
        center.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        XCTAssertEqual(creates, 2)
    }

    func testAccountSwitchStopsOldReaderAndWaitsForNewKeyGate() {
        let center = NotificationCenter()
        let alice = KnowledgeGraphScope(accountID: "alice", keyGeneration: UUID())
        let bob = KnowledgeGraphScope(accountID: "bob", keyGeneration: UUID())
        var current: KnowledgeGraphScope? = alice
        var created: [String] = []
        var stops = 0
        var visible = false
        let lifecycle = GraphSessionLifecycle(isEnabled: { true }, currentScope: { current },
            makeResource: { scope in created.append(scope.accountID); return GraphSessionResource(repository: LifecycleGraphRepository(), stop: { stops += 1 }) },
            onChange: { visible = $0 != nil }, notifications: center)
        lifecycle.startIfAllowed(accountID: "alice")
        current = bob
        lifecycle.accountChanged("bob")
        XCTAssertEqual(stops, 1)
        XCTAssertFalse(visible)
        XCTAssertEqual(created, ["alice"])
        lifecycle.startIfAllowed(accountID: "bob")
        XCTAssertEqual(created, ["alice", "bob"])
        XCTAssertTrue(visible)
    }

    func testScopeChangeDuringFactoryNeverPublishesOldReader() {
        let alice = KnowledgeGraphScope(accountID: "alice", keyGeneration: UUID())
        var current: KnowledgeGraphScope? = alice
        var stops = 0
        var visible = false
        let lifecycle = GraphSessionLifecycle(isEnabled: { true }, currentScope: { current },
            makeResource: { _ in
                current = KnowledgeGraphScope(accountID: "bob", keyGeneration: UUID())
                return GraphSessionResource(repository: LifecycleGraphRepository(), stop: { stops += 1 })
            }, onChange: { visible = $0 != nil }, notifications: NotificationCenter())
        lifecycle.startIfAllowed(accountID: "alice")
        XCTAssertEqual(stops, 1)
        XCTAssertFalse(visible)
    }
}
