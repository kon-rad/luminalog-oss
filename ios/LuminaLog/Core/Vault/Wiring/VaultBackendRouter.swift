import Foundation

/// Decides, per call, whether a repository call goes to Firestore or to the
/// vault of the signed-in account.
///
/// For a Firestore account every call returns nil from `vault()` and the
/// routed repository calls the existing Firestore repository. No vault
/// session is opened and nothing waits on the network: an account never seen
/// on the vault starts on Firestore while the account route is asked in the
/// background.
@MainActor
final class VaultBackendRouter {

    let resolver: VaultBackendResolver
    let runtime: VaultRuntime
    private let currentUid: () -> String?
    private var account: String?

    init(resolver: VaultBackendResolver, runtime: VaultRuntime, currentUid: @escaping () -> String?) {
        self.resolver = resolver
        self.runtime = runtime
        self.currentUid = currentUid
        self.account = currentUid()
        resolver.onChange { [weak self] uid, backend in self?.determined(uid, backend) }
        runtime.onStaleGeneration = { [weak self] in
            Task { @MainActor [weak self] in _ = await self?.resolver.recheck() }
        }
    }

    private func determined(_ uid: String, _ backend: JournalBackend) {
        guard uid == currentUid() else { return }
        switch backend {
        case .firestore:
            if runtime.existing(uid) == nil { runtime.status.clear() }
        case .unavailable:
            runtime.status.showUnavailable()
        case .vault(let account):
            // Open the session now, so that changes left by an earlier session start uploading.
            Task { @MainActor [runtime] in _ = try? await runtime.stack(uid: uid, account: account) }
        }
    }

    /// The signed-in account changed, or the app started. Sessions of other
    /// accounts end; what they staged stays on this device for their next sign-in.
    func accountChanged(to uid: String?) async {
        if uid != account {
            account = uid
            resolver.forget()
        }
        await runtime.closeAll(except: uid)
        guard uid != nil else { return }
        resolver.resolveInBackground()
    }

    /// The vault stack of the signed-in account, or nil when its journal is in Firestore.
    /// Throws `JournalUnavailableError` for a vault account whose store cannot be reached.
    func vault() async throws -> VaultStack? {
        guard let uid = currentUid() else { return nil }
        let backend: JournalBackend
        if let settled = resolver.peek() {
            backend = settled
        } else if resolver.isKnownVault(uid) {
            backend = await resolver.resolve()
        } else {
            resolver.resolveInBackground()
            return nil
        }
        return try await stack(uid, backend)
    }

    private func stack(_ uid: String, _ backend: JournalBackend) async throws -> VaultStack? {
        switch backend {
        case .firestore:
            return nil
        case .unavailable(let reason):
            throw JournalUnavailableError(reason: reason)
        case .vault(let account):
            guard currentUid() == uid else { throw VaultCatalogError.accountChanged }
            return try await runtime.stack(uid: uid, account: account)
        }
    }

    /// The same decision for synchronous code. A vault account whose session is not open yet throws.
    func vaultNow() throws -> VaultStack? {
        guard let uid = currentUid() else { return nil }
        switch resolver.peek() {
        case .firestore:
            return nil
        case .unavailable(let reason):
            throw JournalUnavailableError(reason: reason)
        case .vault:
            guard let stack = runtime.existing(uid) else { throw JournalUnavailableError(reason: .unreachable) }
            return stack
        case nil:
            if resolver.isKnownVault(uid) { throw JournalUnavailableError(reason: .unreachable) }
            return nil
        }
    }

    /// A live stream from whichever store holds the journal.
    ///
    /// Once the backend is known to be Firestore this returns the Firestore
    /// stream itself. Before that, an account never seen on the vault gets the
    /// Firestore values at once, and the stream moves to the vault only if the
    /// account route then says the account was switched.
    func stream<T>(firestore: @escaping @MainActor () -> AsyncStream<T>,
                   vault: @escaping @MainActor (VaultStack) -> AsyncStream<T>,
                   unavailable: (@MainActor () -> AsyncStream<T>)? = nil) -> AsyncStream<T> {
        guard let uid = currentUid() else { return firestore() }
        if resolver.peek() == .firestore { return firestore() }
        return AsyncStream { continuation in
            let task = Task { @MainActor [weak self] in
                defer { continuation.finish() }
                guard let self else { return }
                func forward(_ source: AsyncStream<T>) async {
                    for await value in source { continuation.yield(value) }
                }
                var backend = self.resolver.peek()
                if backend == nil, !self.resolver.isKnownVault(uid) {
                    let early = Task { @MainActor in await forward(firestore()) }
                    let answer = await withTaskCancellationHandler {
                        await self.resolver.resolve()
                    } onCancel: {
                        early.cancel()
                    }
                    if answer == .firestore {
                        await withTaskCancellationHandler { await early.value } onCancel: { early.cancel() }
                        return
                    }
                    early.cancel()
                    backend = answer
                }
                while !Task.isCancelled && self.currentUid() == uid {
                    let settled: JournalBackend
                    if let backend { settled = backend } else { settled = await self.resolver.resolve() }
                    guard !Task.isCancelled else { return }
                    switch settled {
                    case .firestore:
                        await forward(firestore())
                        return
                    case .vault:
                        if let stack = try? await self.stack(uid, settled) {
                            await forward(vault(stack))
                            return
                        }
                    case .unavailable:
                        // Keep journal subscriptions alive through a temporary outage.
                        if let unavailable { await forward(unavailable()); return }
                        break
                    }
                    try? await Task.sleep(for: .seconds(30))
                    guard !Task.isCancelled else { return }
                    backend = nil
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
