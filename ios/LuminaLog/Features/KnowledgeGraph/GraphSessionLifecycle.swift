import Foundation
import UIKit

/// Deliberate release boundary. Enable only in a reviewed change after the
/// physical-device, source invalidation, privacy and performance gates pass.
/// It is not controlled by defaults, a remote flag or a settings toggle.
enum KnowledgeGraphReleaseGate {
    static let enabled = false
}

@MainActor
struct GraphSessionResource {
    let repository: any KnowledgeGraphRepository
    let stop: @MainActor () -> Void
}

/// Owns at most one graph reader. It never constructs a resource until the
/// release gate, unlocked key, authenticated account and data protection agree.
@MainActor
final class GraphSessionLifecycle {
    typealias Factory = @MainActor (KnowledgeGraphScope) throws -> GraphSessionResource
    private let isEnabled: @MainActor () -> Bool
    private let currentScope: @MainActor () -> KnowledgeGraphScope?
    private let makeResource: Factory
    private let onChange: @MainActor ((any KnowledgeGraphRepository)?) -> Void
    private let notifications: NotificationCenter
    private var lockObserver: NSObjectProtocol?
    private var unlockObserver: NSObjectProtocol?
    private var requestedAccount: String?
    private var scope: KnowledgeGraphScope?
    private var resource: GraphSessionResource?

    init(isEnabled: @escaping @MainActor () -> Bool,
         currentScope: @escaping @MainActor () -> KnowledgeGraphScope?,
         makeResource: @escaping Factory,
         onChange: @escaping @MainActor ((any KnowledgeGraphRepository)?) -> Void,
         notifications: NotificationCenter = .default) {
        self.isEnabled = isEnabled
        self.currentScope = currentScope
        self.makeResource = makeResource
        self.onChange = onChange
        self.notifications = notifications
        lockObserver = notifications.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
                                                 object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.suspendForLock() }
        }
        unlockObserver = notifications.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification,
                                                   object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let account = self.requestedAccount else { return }
                self.startIfAllowed(accountID: account)
            }
        }
    }

    deinit {
        if let lockObserver { notifications.removeObserver(lockObserver) }
        if let unlockObserver { notifications.removeObserver(unlockObserver) }
    }

    /// Called only after KeyGate opens for this account. Repeated calls are
    /// idempotent; a changed key generation creates a new reader.
    func startIfAllowed(accountID: String) {
        guard isEnabled(), let nextScope = currentScope(), nextScope.accountID == accountID else {
            clear(preserveRequest: false)
            return
        }
        requestedAccount = accountID
        if scope == nextScope, resource != nil { return }
        clear(preserveRequest: true)
        do {
            let next = try makeResource(nextScope)
            // A factory can synchronously trigger an auth/key transition.
            guard isEnabled(), currentScope() == nextScope else {
                next.stop()
                onChange(nil)
                return
            }
            scope = nextScope
            resource = next
            onChange(next.repository)
        } catch {
            onChange(nil)
        }
    }

    /// Authentication callbacks never start a new graph before KeyGate opens.
    func accountChanged(_ accountID: String?) {
        guard let accountID, accountID == requestedAccount else {
            clear(preserveRequest: false)
            return
        }
        // A duplicate auth event while protected data is locked must not
        // erase the already-unlocked session's pending resume request.
        guard let activeScope = scope else { return }
        guard currentScope() != activeScope else { return }
        let replacement = currentScope()
        clear(preserveRequest: true)
        if replacement?.accountID == accountID { startIfAllowed(accountID: accountID) }
    }

    func stop() { clear(preserveRequest: false) }

    private func suspendForLock() { clear(preserveRequest: true) }

    private func clear(preserveRequest: Bool) {
        let previous = resource
        resource = nil
        scope = nil
        if !preserveRequest { requestedAccount = nil }
        // Close the owner's and all source publication gates synchronously
        // before the view receives nil and releases its old reader.
        previous?.stop()
        onChange(nil)
    }
}
