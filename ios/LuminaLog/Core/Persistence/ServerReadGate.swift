import FirebaseFirestore
import Foundation

/// Limits how often a whole-collection read goes to the server.
///
/// Firestore bills one read per document every time a query is answered by the
/// server. Several features sweep the whole journal, every chat or every fact
/// (memory extraction, retrieval for chat and calls, the Memory screen, an
/// entry's More tab), and they used to hit the server on every use. A journal
/// of a few hundred entries then costs thousands of reads for a short session.
///
/// After one confirmed server read of a query, the same query is answered from
/// the local cache for a while. The cache already holds every document that
/// read returned, plus anything written on this device since, so only a change
/// made on another device can be missed, and only until the window ends.
final class ServerReadGate: @unchecked Sendable {

    static let shared = ServerReadGate()

    /// Whole collections that change as the user writes.
    static let collectionWindow: TimeInterval = 5 * 60
    /// One chat's messages: append-only, and new ones are written on this device.
    static let messagesWindow: TimeInterval = 30 * 60

    private let lock = NSLock()
    private var confirmed: [String: Date] = [:]
    private let now: @Sendable () -> Date

    init(now: @escaping @Sendable () -> Date = Date.init) {
        self.now = now
    }

    /// True when `key` was read from the server within `window`.
    func isFresh(_ key: String, window: TimeInterval = ServerReadGate.collectionWindow) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let last = confirmed[key] else { return false }
        return now().timeIntervalSince(last) < window
    }

    /// Where the next read of `key` should come from.
    func source(for key: String, window: TimeInterval = ServerReadGate.collectionWindow) -> FirestoreSource {
        isFresh(key, window: window) ? .cache : .default
    }

    /// Records that the server just answered `key` in full.
    func confirm(_ key: String) {
        lock.lock()
        confirmed[key] = now()
        lock.unlock()
    }

    /// Forgets everything, for sign-out or an account switch.
    func reset() {
        lock.lock()
        confirmed.removeAll()
        lock.unlock()
    }
}
