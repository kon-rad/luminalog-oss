import Foundation

// Which store holds an account's journal: Firestore or the vault.
//
// The answer comes from `GET /v1/vault/account`, asked once per account and
// session. The rules are the ones the web client follows (web/src/lib/data/backend.ts):
//
//   firestore    The account was never moved. Every repository call goes to the
//                existing Firestore repository, unchanged.
//   vault        The account was switched. Repositories use the vault. The
//                device remembers this.
//   unavailable  The account is known to be on the vault, but the route failed,
//                answered 503, or no longer lists the account. A switched
//                account is fenced in Firestore, so falling back would show
//                stale entries and lose new ones. Nothing is read or written.
//
// An account this device has never seen on the vault uses Firestore at once,
// without waiting for the route: for those accounts the route is only a
// question, and the app must work exactly as before when no answer arrives.

enum JournalBackend: Equatable {
    case firestore
    case vault(VaultAccount)
    case unavailable(JournalUnavailableReason)
}

enum JournalUnavailableReason: String, Equatable {
    /// The account route could not be reached or failed.
    case unreachable
    /// The API answered 503: no catalog configured or reachable.
    case vaultUnavailable
    /// The API no longer lists this account as a vault account, without a recorded rollback.
    case accountMissing
}

/// A repository was called for a vault account whose store cannot be reached.
struct JournalUnavailableError: LocalizedError, Equatable {
    let reason: JournalUnavailableReason
    var errorDescription: String? { "Your journal is unavailable right now. Nothing was read or changed." }
}

/// What this device last learned about an account. Survives relaunches.
protocol VaultLastKnownStore: AnyObject {
    func backend(for uid: String) -> String?
    func setBackend(_ backend: String, for uid: String)
}

final class UserDefaultsVaultLastKnownStore: VaultLastKnownStore {
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The key does not carry the account ID.
    private func key(_ uid: String) -> String {
        "vault.backend." + String(VaultHash.sha256Hex(Data("argo-vault-backend|\(uid)".utf8)).prefix(32))
    }

    func backend(for uid: String) -> String? { defaults.string(forKey: key(uid)) }
    func setBackend(_ backend: String, for uid: String) { defaults.set(backend, forKey: key(uid)) }
}

@MainActor
final class VaultBackendResolver {

    static let rolledBack = "rolled_back"

    private struct Entry {
        var task: Task<JournalBackend, Never>
        var settled: JournalBackend?
        /// When set, the route is asked again after this time.
        var expiresAt: Date?
    }

    private let currentUid: () -> String?
    private let fetchAccount: (String) async throws -> VaultAccount
    private let lastKnown: VaultLastKnownStore
    private let now: () -> Date
    private let retryAfter: TimeInterval
    private var cache: [String: Entry] = [:]
    private var listeners: [UUID: (String, JournalBackend) -> Void] = [:]
    /// Calls to the account route, for tests.
    private(set) var lookups = 0

    /// `fetchAccount` is `GET /v1/vault/account` for that account and throws on any failure.
    init(currentUid: @escaping () -> String?, fetchAccount: @escaping (String) async throws -> VaultAccount,
         lastKnown: VaultLastKnownStore, now: @escaping () -> Date = Date.init, retryAfter: TimeInterval = 30) {
        self.currentUid = currentUid
        self.fetchAccount = fetchAccount
        self.lastKnown = lastKnown
        self.now = now
        self.retryAfter = retryAfter
    }

    /// Called whenever an account's backend is determined.
    @discardableResult
    func onChange(_ listener: @escaping (String, JournalBackend) -> Void) -> UUID {
        let token = UUID()
        listeners[token] = listener
        return token
    }

    func removeListener(_ token: UUID) { listeners[token] = nil }

    /// True when this device has seen the account on the vault and no rollback since.
    func isKnownVault(_ uid: String) -> Bool { lastKnown.backend(for: uid) == "vault" }

    /// A vault uses per-entry processing and explicit history tools. Never
    /// start a legacy corpus scan while the account is unknown or offline.
    func allowsLegacyScan(uid: String) async -> Bool {
        guard currentUid() == uid, await resolve() == .firestore else { return false }
        return !Task.isCancelled && currentUid() == uid && !isKnownVault(uid) && cache[uid]?.expiresAt == nil
    }

    /// The backend of the signed-in account, if already determined in this session.
    func peek() -> JournalBackend? {
        guard let uid = currentUid() else { return .firestore }
        guard let entry = cache[uid], let settled = entry.settled else { return nil }
        if let expiresAt = entry.expiresAt, expiresAt <= now() { return nil }
        return settled
    }

    /// The backend of the signed-in account. Asks the API on first use per account.
    func resolve() async -> JournalBackend {
        // Signed out: the Firestore repositories report that themselves.
        guard let uid = currentUid() else { return .firestore }
        if let entry = cache[uid] {
            if entry.settled == nil { return await entry.task.value }
            if let settled = entry.settled, entry.expiresAt.map({ $0 > now() }) ?? true { return settled }
        }
        let task = Task { @MainActor [weak self] () -> JournalBackend in
            guard let self else { return .firestore }
            let (state, transient) = await self.load(uid)
            // A newer lookup, or a sign-out, replaced this one.
            guard self.cache[uid] != nil else { return state }
            self.cache[uid]?.settled = state
            self.cache[uid]?.expiresAt = transient ? self.now().addingTimeInterval(self.retryAfter) : nil
            for listener in self.listeners.values { listener(uid, state) }
            return state
        }
        cache[uid] = Entry(task: task, settled: nil, expiresAt: nil)
        return await task.value
    }

    /// Ask in the background. For an account never seen on the vault, so that nothing waits on the route.
    func resolveInBackground() {
        guard let uid = currentUid() else { return }
        if let entry = cache[uid], entry.settled == nil || entry.expiresAt.map({ $0 > now() }) ?? true { return }
        Task { @MainActor [weak self] in _ = await self?.resolve() }
    }

    private func load(_ uid: String) async -> (JournalBackend, transient: Bool) {
        let wasVault = isKnownVault(uid)
        lookups += 1
        let account: VaultAccount
        do {
            account = try await fetchAccount(uid)
        } catch {
            if !wasVault {
                // An API without the route (404) will not grow one during this session.
                if case VaultCatalogError.http(status: 404, _) = error { return (.firestore, false) }
                return (.firestore, true)
            }
            if case VaultCatalogError.unavailable = error { return (.unavailable(.vaultUnavailable), true) }
            return (.unavailable(.unreachable), true)
        }
        if account.isVault {
            lastKnown.setBackend("vault", for: uid)
            return (.vault(account), false)
        }
        if wasVault {
            // A recorded rollback is the only way back to Firestore. A plain
            // "firestore" answer for a known vault account means the API lost its
            // catalog: it answers that for every account when no database is set.
            if account.migrationState == Self.rolledBack {
                lastKnown.setBackend("firestore", for: uid)
                return (.firestore, false)
            }
            return (.unavailable(.accountMissing), true)
        }
        return (.firestore, false)
    }

    /// Forget what was determined, for one account or all. Called when the signed-in account changes.
    func forget(_ uid: String? = nil) {
        if let uid {
            cache[uid]?.task.cancel()
            cache[uid] = nil
        } else {
            cache.values.forEach { $0.task.cancel() }
            cache.removeAll()
        }
    }

    /// Ask the API again now.
    func recheck() async -> JournalBackend {
        if let uid = currentUid() { cache[uid] = nil }
        return await resolve()
    }
}
