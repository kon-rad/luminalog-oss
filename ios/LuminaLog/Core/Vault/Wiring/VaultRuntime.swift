import Foundation
import CryptoKit

/// A value shared between the main actor and the sync engine's actor.
final class VaultAtomic<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

/// How media of a vault account is stored: new objects go under `vault/objects/`
/// in the account's own storage root, through the vault object route.
struct VaultMediaRoute {
    let uid: String
    /// A URL to PUT a new object to, sent with `Content-Type: application/octet-stream`.
    let uploadURL: (_ ref: String) async throws -> URL
    /// A URL to GET an object from.
    let downloadURL: (_ ref: String) async throws -> URL
    let delete: (_ ref: String) async throws -> Void

    static let contentType = "application/octet-stream"

    /// The storage key the media pipeline carries for a new object of this account.
    func newStorageKey() -> String {
        VaultRecordMapping.storageKey(forRef: VaultFormat.newObjectKey(), uid: uid)
    }

    /// The root-relative reference of a storage key this route owns, or nil for a key written before the switch.
    func ref(forStorageKey key: String) -> String? {
        guard let ref = VaultRecordMapping.ref(forStorageKey: key, uid: uid), ref.hasPrefix(VaultFormat.objectPrefix) else {
            return nil
        }
        return ref
    }
}

/// What a session factory hands back: one unlocked session and how to end it.
struct VaultOpenedSession {
    let session: VaultSession
    let engine: VaultSyncEngine
    /// Where the ID indexes of this account are kept. Nil keeps them in memory.
    var indexDirectory: URL?
    /// Where voice turns are written before they are staged. Nil skips the file.
    var voiceTurnDirectory: URL?
    var media: VaultMediaRoute?
    /// Called when the account moved to another storage generation.
    var setStorageGeneration: (Int) -> Void = { _ in }
    var close: () async -> Void = {}
}

@MainActor
protocol VaultSessionFactory: AnyObject {
    func markdown(uid: String, account: VaultAccount) throws -> MarkdownRepository?
    func open(uid: String, account: VaultAccount) async throws -> VaultOpenedSession
    /// Changes of an account that are staged on this device, counted without opening a session.
    func stagedCount(uid: String) async -> Int
}

extension VaultSessionFactory {
    func markdown(uid: String, account: VaultAccount) throws -> MarkdownRepository? { nil }
    func stagedCount(uid: String) async -> Int { 0 }
}

/// The repositories of one vault account, over one session.
@MainActor
final class VaultStack {
    let uid: String
    private(set) var account: VaultAccount
    let opened: VaultOpenedSession
    let journals: VaultJournalRepository
    let chats: VaultChatRepository
    let profiles: VaultProfileRepository
    let dailyReports: VaultDailyReportRepository
    let encouragements: VaultEncouragementRepository
    let userFacts: VaultUserFactRepository

    var session: VaultSession { opened.session }
    var engine: VaultSyncEngine { opened.engine }

    init(uid: String, account: VaultAccount, opened: VaultOpenedSession, profileBase: VaultProfileRepository.Base) {
        self.uid = uid
        self.account = account
        self.opened = opened
        let session = opened.session
        let reports = VaultIdIndex(session: session, type: VaultDocumentSpec.dailyReport.type, directory: opened.indexDirectory)
        journals = VaultJournalRepository(session: session)
        chats = VaultChatRepository(session: session, voiceTurnDirectory: opened.voiceTurnDirectory,
                                    combineCalls: account.supportsCallSave)
        profiles = VaultProfileRepository(session: session, base: profileBase)
        dailyReports = VaultDailyReportRepository(session: session, index: reports)
        encouragements = VaultEncouragementRepository(session: session, index: reports)
        userFacts = VaultUserFactRepository(session: session, indexDirectory: opened.indexDirectory)
    }

    func adopt(_ next: VaultAccount) async {
        guard next.storageGeneration != account.storageGeneration else { return }
        account = next
        opened.setStorageGeneration(next.storageGeneration)
        await engine.resume(storageGeneration: next.storageGeneration)
    }
}

/// Opens the vault session of the signed-in account on first use, keeps it for
/// the session, and ends it when the account changes. Staged changes are never
/// removed here: they stay in the pending store of their account.
@MainActor
final class VaultRuntime {

    private let factory: VaultSessionFactory
    private let profileBase: VaultProfileRepository.Base
    let status: VaultSyncStatusModel
    private var opening: [String: Task<VaultStack, Error>] = [:]
    private var stacks: [String: VaultStack] = [:]
    /// Sessions opened, for the test that proves a Firestore account opens none.
    private(set) var sessionsOpened = 0
    /// Called when the engine reports that the account moved to another storage generation.
    var onStaleGeneration: (() -> Void)?

    init(factory: VaultSessionFactory, profileBase: VaultProfileRepository.Base, status: VaultSyncStatusModel) {
        self.factory = factory
        self.profileBase = profileBase
        self.status = status
    }

    func markdownJournals(uid: String, account: VaultAccount) throws -> MarkdownJournalRepository {
        guard let files = try factory.markdown(uid: uid, account: account) else { throw VaultCatalogError.vaultMismatch }
        return MarkdownJournalRepository(files: files, uid: uid)
    }

    /// The stack already open for an account, without waiting.
    func existing(_ uid: String) -> VaultStack? { stacks[uid] }

    func stack(uid: String, account: VaultAccount) async throws -> VaultStack {
        if account.documentFormat != nil {
            guard account.documentFormat == "argo-md/1", account.minFormatVersion == 3,
                  account.storageKind == "argo_s3", !account.fileMode else { throw VaultCatalogError.vaultMismatch }
        }
        if let stack = stacks[uid], stack.account.vaultId == account.vaultId, stack.account.documentFormat == account.documentFormat {
            await stack.adopt(account)
            return stack
        }
        if let opening = opening[uid] { return try await opening.value }
        let task = Task { @MainActor [factory, profileBase] () throws -> VaultStack in
            let opened = try await factory.open(uid: uid, account: account)
            return VaultStack(uid: uid, account: account, opened: opened, profileBase: profileBase)
        }
        opening[uid] = task
        defer { opening[uid] = nil }
        let stack = try await task.value
        if let replaced = stacks[uid] { await replaced.opened.close() }
        stacks[uid] = stack
        sessionsOpened += 1
        await watch(stack)
        // Voice turns a previous session wrote to disk and could not stage.
        Task { @MainActor in await stack.chats.replayStagedVoiceTurns() }
        return stack
    }

    private func watch(_ stack: VaultStack) async {
        let uid = stack.uid
        let apply: @Sendable (VaultSyncStatus) -> Void = { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self, self.stacks[uid] === stack else { return }
                self.status.apply(status)
                if status.block == .staleGeneration { self.onStaleGeneration?() }
            }
        }
        await stack.engine.onStatus(apply)
        status.apply(await stack.engine.status)
    }

    /// Changes of an account that are staged on this device and not yet committed.
    func pendingCount(uid: String?) async -> Int {
        guard let uid else { return 0 }
        guard let stack = stacks[uid] else { return await factory.stagedCount(uid: uid) }
        return await stack.engine.pendingOperations().count
    }

    /// End every session that does not belong to `uid`. Nothing staged is discarded.
    func closeAll(except uid: String? = nil) async {
        for (owner, stack) in stacks where owner != uid {
            stacks[owner] = nil
            await stack.opened.close()
        }
        if uid == nil || stacks[uid ?? ""] == nil { status.clear() }
    }
}

// MARK: - Production session factory

/// Builds the real session: signed URLs for storage, the catalog routes, the
/// pending store under Application Support and the encrypted object cache under Caches.
@MainActor
final class LiveVaultSessionFactory: VaultSessionFactory {

    private let baseURL: URL
    private let keys: UserKeyStore
    private let currentAccount: @Sendable () -> String?
    private let token: @Sendable (Bool) async throws -> String

    /// `baseURL` is the API root; the vault routes are under `/v1/vault`.
    init(baseURL: URL, keys: UserKeyStore, currentAccount: @escaping @Sendable () -> String?,
         token: @escaping @Sendable (Bool) async throws -> String) {
        self.baseURL = baseURL
        self.keys = keys
        self.currentAccount = currentAccount
        self.token = token
    }

    private var vaultURL: URL { baseURL.appendingPathComponent("v1/vault") }

    /// A catalog client for the account route alone, before any session exists.
    func accountClient(uid: String) -> URLSessionCatalogClient {
        URLSessionCatalogClient(
            baseURL: vaultURL, gate: VaultAccountGate(account: uid, currentAccount: currentAccount), deviceId: "",
            token: token)
    }

    /// Shared entry and conversation route. Only a legacy account returns nil.
    func markdown(uid: String, account: VaultAccount) throws -> MarkdownRepository? {
        guard let format = account.documentFormat else { return nil }
        guard format == "argo-md/1", account.isVault, account.storageKind == "argo_s3",
              !account.fileMode, !account.writesPaused, currentAccount() == uid else {
            throw VaultCatalogError.vaultMismatch
        }
        let client = accountClient(uid: uid)
        let key: () throws -> VaultKey = { [keys, currentAccount] in
            guard currentAccount() == uid, keys.ownerID == uid, let raw = keys.currentDataKey else {
                throw VaultSyncEngineError.locked
            }
            return try VaultKey(raw)
        }
        _ = try key()
        return try MarkdownRepository(owner: uid, vault: account.vaultId, generation: account.storageGeneration,
            directory: VaultPendingOperationStore.defaultDirectory(), unlocked: key) { body in
                do { return try await client.markdown(body) }
                catch VaultCatalogError.http(let status, let code) where status == 412 || (status == 409 && code == "markdown_conflict") {
                    throw VaultError.preconditionFailed(key: body["key"]?.stringValue ?? "", status: status)
                }
            }
    }

    /// The client that starts and follows the move of a Firestore account to its vault.
    func migrationClient(uid: String) async -> VaultMigrationAPI? {
        guard let directory = try? VaultPendingOperationStore.defaultDirectory(),
              let deviceId = try? await VaultPendingOperationStore(uid: uid, directory: directory).deviceId() else { return nil }
        return URLSessionCatalogClient(
            baseURL: vaultURL, gate: VaultAccountGate(account: uid, currentAccount: currentAccount), deviceId: deviceId,
            token: token)
    }

    func stagedCount(uid: String) async -> Int {
        guard let directory = try? VaultPendingOperationStore.defaultDirectory(),
              let pending = try? VaultPendingOperationStore(uid: uid, directory: directory) else { return 0 }
        return (try? await pending.count()) ?? 0
    }

    func open(uid: String, account: VaultAccount) async throws -> VaultOpenedSession {
        let gate = VaultAccountGate(account: uid, currentAccount: currentAccount)
        if account.documentFormat != nil {
            guard account.documentFormat == "argo-md/1", account.minFormatVersion == 3,
                  account.storageKind == "argo_s3", !account.fileMode else { throw VaultCatalogError.vaultMismatch }
        }
        let generation = VaultAtomic(account.storageGeneration)
        let store = SignedURLVaultObjectStore(
            endpoint: vaultURL.appendingPathComponent("object-urls"), gate: gate,
            storageGeneration: { generation.value }, token: token, formatVersion: account.documentFormat != nil ? 3 : account.fileMode ? 2 : 1)
        let directory = try VaultPendingOperationStore.defaultDirectory()
        let pending = try VaultPendingOperationStore(uid: uid, directory: directory)
        let deviceId = try await pending.deviceId()
        let catalog = URLSessionCatalogClient(baseURL: vaultURL, gate: gate, deviceId: deviceId, token: token, metadataOnly: account.documentFormat != nil)

        // The data key is the account's own key. It is read on the main actor and
        // handed to the engine through a box, and removed when the key is revoked.
        let box = VaultAtomic<SymmetricKey?>(nil)
        let keys = self.keys
        let refresh: @MainActor () -> Void = { box.value = keys.ownerID == uid ? keys.currentDataKey : nil }
        refresh()
        let key: @Sendable () throws -> VaultKey = {
            guard let raw = box.value else { throw VaultSyncEngineError.locked }
            return try VaultKey(raw)
        }

        let engine = try VaultSyncEngine(
            uid: uid, vaultId: account.vaultId, storageGeneration: account.storageGeneration, store: store,
            catalog: catalog, pending: pending, deviceId: deviceId, key: key, fileMode: account.fileMode, metadataOnly: account.documentFormat != nil)
        // When the key arrives after the session opened, what was waiting for it starts uploading.
        let observer = keys.observeGeneration {
            refresh()
            if box.value != nil { Task { await engine.drain() } }
        }
        let cache = try? VaultEncryptedObjectCache(uid: uid, directory: try VaultEncryptedObjectCache.defaultDirectory())
        let session = VaultSession(
            uid: uid, vaultId: account.vaultId, store: store, catalog: catalog, engine: engine, key: key, objectCache: cache)
        await session.start()
        // Changes left by an earlier session start uploading; nothing waits for them.
        Task { await engine.start() }

        func signed(_ ref: String, _ op: String) async throws -> URL {
            var request = VaultObjectURLRequest(key: ref, op: op)
            if op == "put" { request.contentType = VaultMediaRoute.contentType }
            let url = try await store.signedURL(request)
            // The transfer sends the content type itself. Anything else the API
            // signed (the create-only condition of a new object) is registered
            // for the URL, and the upload code adds it to the request.
            var extra: [String: String] = [:]
            for header in url.headers where header.name.lowercased() != "content-type" {
                extra[header.name] = header.value
            }
            if op == "put" {
                SignedUploadHeaders.shared.set(extra, for: url.url)
            } else if !extra.isEmpty {
                throw VaultCatalogError.malformed("object-urls headers for \(ref)")
            }
            return url.url
        }
        let folder = String(VaultHash.sha256Hex(Data("argo-vault-index|\(uid)".utf8)).prefix(32))
        return VaultOpenedSession(
            session: session, engine: engine,
            indexDirectory: directory.appendingPathComponent("index", isDirectory: true).appendingPathComponent(folder, isDirectory: true),
            voiceTurnDirectory: directory.appendingPathComponent("voice-turns", isDirectory: true).appendingPathComponent(folder, isDirectory: true),
            media: VaultMediaRoute(
                uid: uid, uploadURL: { try await signed($0, "put") }, downloadURL: { try await signed($0, "get") },
                delete: { try await store.delete($0) }),
            setStorageGeneration: { generation.value = $0 },
            close: {
                gate.close()
                keys.removeGenerationObserver(observer)
                box.value = nil
                await session.dispose()
                await engine.dispose()
                await store.close()
            })
    }
}
