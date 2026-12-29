import Foundation

/// Only a resolved vault may serve journal data. Migration uses its own API.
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
            if account.documentFormat != nil {
                Task { @MainActor [runtime] in await runtime.closeAll() }
                return
            }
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

    func journals() async throws -> JournalRepository {
        guard let uid = currentUid() else { throw VaultCatalogError.accountChanged }
        let backend = await resolver.resolve()
        guard uid == currentUid() else { throw VaultCatalogError.accountChanged }
        if case .vault(let account) = backend, account.documentFormat != nil {
            return try runtime.markdownJournals(uid: uid, account: account)
        }
        return try await stack(uid, backend).journals
    }

    func chats() async throws -> ChatRepository {
        guard let uid = currentUid() else { throw VaultCatalogError.accountChanged }
        let backend = await resolver.resolve()
        guard uid == currentUid() else { throw VaultCatalogError.accountChanged }
        if case .vault(let account) = backend, account.documentFormat != nil {
            return MarkdownChats(try runtime.markdownJournals(uid: uid, account: account))
        }
        return try await stack(uid, backend).chats
    }

    func chatsNow() throws -> ChatRepository {
        if let uid = currentUid(), case .vault(let account) = resolver.peek(), account.documentFormat != nil {
            return MarkdownChats(try runtime.markdownJournals(uid: uid, account: account))
        }
        return try vaultNow().chats
    }

    func vault() async throws -> VaultStack {
        guard let uid = currentUid() else { throw VaultCatalogError.accountChanged }
        let backend = await resolver.resolve()
        return try await stack(uid, backend)
    }

    private func stack(_ uid: String, _ backend: JournalBackend) async throws -> VaultStack {
        switch backend {
        case .firestore:
            throw JournalUnavailableError(reason: .accountMissing)
        case .unavailable(let reason):
            throw JournalUnavailableError(reason: reason)
        case .vault(let account):
            guard currentUid() == uid else { throw VaultCatalogError.accountChanged }
            return try await runtime.stack(uid: uid, account: account)
        }
    }

    /// The same decision for synchronous code. A vault account whose session is not open yet throws.
    func vaultNow() throws -> VaultStack {
        guard let uid = currentUid() else { throw VaultCatalogError.accountChanged }
        switch resolver.peek() {
        case .firestore:
            throw JournalUnavailableError(reason: .accountMissing)
        case .unavailable(let reason):
            throw JournalUnavailableError(reason: reason)
        case .vault(let account):
            guard account.documentFormat == nil else { throw VaultCatalogError.vaultMismatch }
            guard let stack = runtime.existing(uid) else { throw JournalUnavailableError(reason: .unreachable) }
            return stack
        case nil:
            throw JournalUnavailableError(reason: .unreachable)
        }
    }

    func stream<T>(vault: @escaping @MainActor (VaultStack) -> AsyncStream<T>,
                   markdown: (@MainActor (MarkdownJournalRepository) -> AsyncStream<T>)? = nil,
                   unavailable: (@MainActor () -> AsyncStream<T>)? = nil) -> AsyncStream<T> {
        guard let uid = currentUid() else { return AsyncStream { $0.finish() } }
        return AsyncStream { continuation in
            let task = Task { @MainActor [weak self] in
                defer { continuation.finish() }
                guard let self else { return }
                func forward(_ source: AsyncStream<T>) async {
                    for await value in source { continuation.yield(value) }
                }
                var backend = self.resolver.peek()
                while !Task.isCancelled && self.currentUid() == uid {
                    let settled: JournalBackend
                    if let backend { settled = backend } else { settled = await self.resolver.resolve() }
                    guard !Task.isCancelled, self.currentUid() == uid else { return }
                    switch settled {
                    case .firestore:
                        if let unavailable { await forward(unavailable()) }
                        return
                    case .vault(let account):
                        if account.documentFormat != nil {
                            guard let markdown else { return }
                            if let journals = try? self.runtime.markdownJournals(uid: uid, account: account) {
                                await forward(markdown(journals))
                                return
                            }
                        } else if let stack = try? await self.stack(uid, settled) {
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
