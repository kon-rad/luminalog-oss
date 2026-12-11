import CryptoKit
import Foundation
import GRDB
import SQLCipher
import UIKit

enum GraphDatabaseError: Error, Equatable {
    case accountUnavailable
    case keyUnavailable
    case protectedDataUnavailable
    case cipherUnavailable
    case closed
    case resultLimitExceeded
    case unsupportedSQL
    case closeFailed
}

/// Materialized values only: no database connection, cursor or SQLite
/// statement can cross the graph's account/lock lifecycle boundary.
enum GraphSQLValue: Equatable, Sendable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)

    fileprivate var databaseValue: DatabaseValue {
        switch self {
        case .null: return .null
        case .integer(let value): return value.databaseValue
        case .real(let value): return value.databaseValue
        case .text(let value): return value.databaseValue
        case .blob(let value): return value.databaseValue
        }
    }

    fileprivate init(_ value: DatabaseValue) {
        switch value.storage {
        case .null: self = .null
        case .int64(let value): self = .integer(value)
        case .double(let value): self = .real(value)
        case .string(let value): self = .text(value)
        case .blob(let value): self = .blob(value)
        }
    }

    fileprivate var materializedByteCount: Int {
        switch self {
        case .null, .integer, .real: return 64
        // The fixed charge covers array/value overhead; a conservative
        // multiplier accounts for alternate string representations.
        case .text(let value): return 64 + value.utf8.count * 4
        case .blob(let value): return 64 + value.count
        }
    }
}

struct GraphSQLCommand: Sendable {
    let sql: String
    let arguments: [GraphSQLValue]

    init(_ sql: String, _ arguments: [GraphSQLValue] = []) {
        self.sql = sql
        self.arguments = arguments
    }
}

/// Reject comments and additional statements before SQLite prepares anything:
/// some PRAGMAs can have effects during preparation rather than execution.
private func graphIsSingleStatement(_ sql: String) -> Bool {
    let bytes = Array(sql.utf8)
    var quote: UInt8?
    var i = 0
    while i < bytes.count {
        let byte = bytes[i]
        if let current = quote {
            if byte == current {
                if current != 93, i + 1 < bytes.count, bytes[i + 1] == current {
                    i += 2
                    continue
                }
                quote = nil
            }
        } else {
            if byte == 39 || byte == 34 || byte == 96 { quote = byte }
            else if byte == 91 { quote = 93 }
            else if (byte == 45 && i + 1 < bytes.count && bytes[i + 1] == 45)
                || (byte == 47 && i + 1 < bytes.count && bytes[i + 1] == 42) { return false }
            else if byte == 59 {
                return bytes.dropFirst(i + 1).allSatisfy { [9, 10, 11, 12, 13, 32].contains($0) }
            }
        }
        i += 1
    }
    return quote == nil
}

/// Only application-authored single statements are accepted. GRDB's
/// makeStatement independently checks for additional statements.
private func graphAllowsSQL(_ sql: String, readOnly: Bool) -> Bool {
    guard graphIsSingleStatement(sql) else { return false }
    let words = sql.split(whereSeparator: { $0.isWhitespace || $0 == "(" })
        .prefix(3).map { $0.uppercased() }
    guard let first = words.first else { return false }
    if readOnly { return first == "SELECT" || first == "WITH" }
    if ["INSERT", "UPDATE", "DELETE", "REPLACE"].contains(first) { return true }
    guard words.count >= 2 else { return false }
    if first == "CREATE", words[1] == "TABLE" || words[1] == "INDEX" { return true }
    if first == "CREATE", words.count >= 3, words[1] == "UNIQUE", words[2] == "INDEX" { return true }
    if first == "ALTER", words[1] == "TABLE" { return true }
    if first == "DROP", words[1] == "TABLE" || words[1] == "INDEX" { return true }
    return false
}

/// Read by SQLite's progress callback on the database queue and written on the
/// main actor before interrupt/close. The callback covers the race where a
/// lock arrives just before sqlite3_step starts and interrupt alone is a no-op.
private final class GraphCancellationGate: @unchecked Sendable {
    private let lock = NSLock()
    private let commitLock = NSLock()
    private var cancellationRequested = false
    #if DEBUG
    private var probe: (@Sendable () -> Void)?
    private var hooks: [GraphTestStage: @Sendable () -> Void] = [:]
    func setProbe(_ probe: @escaping @Sendable () -> Void) {
        lock.lock()
        self.probe = probe
        lock.unlock()
    }
    func setHook(_ stage: GraphTestStage, _ hook: @escaping @Sendable () -> Void) {
        lock.lock()
        hooks[stage] = hook
        lock.unlock()
    }
    func hit(_ stage: GraphTestStage) {
        lock.lock()
        let hook = hooks.removeValue(forKey: stage)
        lock.unlock()
        hook?()
    }
    #endif
    func requestCancellation() {
        lock.lock()
        cancellationRequested = true
        lock.unlock()
    }
    func check() throws {
        lock.lock()
        let cancelled = cancellationRequested
        lock.unlock()
        if cancelled { throw GraphDatabaseError.closed }
    }
    /// Serializes authorization plus COMMIT against completion of revocation.
    /// A commit that already holds this lock linearizes before revocation.
    func commit(_ body: () throws -> Void) throws {
        commitLock.lock()
        defer { commitLock.unlock() }
        try check()
        try body()
    }
    func waitForCommitBoundary() {
        commitLock.lock()
        commitLock.unlock()
    }
    func shouldInterrupt() -> Bool {
        lock.lock()
        let result = cancellationRequested
        #if DEBUG
        let callback = probe
        probe = nil
        #endif
        lock.unlock()
        #if DEBUG
        callback?()
        #endif
        return result
    }
}

#if DEBUG
enum GraphTestStage: Hashable {
    case beforeFirstCommand
    case beforeCommit
    case afterCommitAuthorization
    case afterReadRow
}
#endif

/// DatabaseQueue creates one connection. Do not retain its derived key in the
/// GRDB configuration closure after that connection has been prepared.
private final class OneShotGraphKey: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Data
    private var used = false

    init(_ bytes: Data) { self.bytes = bytes }

    func apply(to db: Database) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !used else { throw GraphDatabaseError.keyUnavailable }
        used = true
        defer { bytes.resetBytes(in: 0..<bytes.count) }
        try db.usePassphrase(bytes)
    }
}

/// An account-scoped, rebuildable index. Owner writes remain in their durable
/// repositories; this database must never be used to acknowledge those writes.
///
/// Callers must close this object and discard decrypted views on sign-out,
/// direct account switch and lock. Every operation also rechecks the current
/// account and key generation so stale work fails closed if a transition races.
@MainActor
final class GraphDatabase {
    let accountID: String
    private let keys: UserKeyStore
    private let currentAccountID: @MainActor () -> String?
    private let protectedDataAvailable: @MainActor () -> Bool
    private let generation: UUID
    private let cancellation = GraphCancellationGate()
    private var queue: DatabaseQueue?
    private var lockObserver: NSObjectProtocol?
    private var closeTask: Task<Error?, Never>?
    private var closingQueue: DatabaseQueue?
    private var closeAttempt = 0
    private var retryingClose = false
    /// A leaked SQLite statement can make sqlite3_close return SQLITE_BUSY.
    /// Revocation of wrapper access still occurs, but connection closure has
    /// not been proven when this flag is set.
    private(set) var closeFailed = false
    private(set) var closeError: Error?

    /// `directory` is the parent of the private graph directory, injectable for
    /// synthetic tests. The account identifier never appears in the filename.
    init(
        accountID: String,
        keys: UserKeyStore,
        currentAccountID: @escaping @MainActor () -> String?,
        directory: URL? = nil,
        protectedDataAvailable: @escaping @MainActor () -> Bool = { UIApplication.shared.isProtectedDataAvailable }
    ) throws {
        guard !accountID.isEmpty, currentAccountID() == accountID, keys.ownerID == accountID else {
            throw GraphDatabaseError.accountUnavailable
        }
        guard protectedDataAvailable() else { throw GraphDatabaseError.protectedDataUnavailable }
        guard let dek = keys.currentDataKey else { throw GraphDatabaseError.keyUnavailable }

        self.accountID = accountID
        self.keys = keys
        self.currentAccountID = currentAccountID
        self.protectedDataAvailable = protectedDataAvailable
        self.generation = keys.generation

        let base: URL
        if let directory {
            base = directory
        } else {
            base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        }
        var graphDirectory = base.appendingPathComponent("KnowledgeGraph", isDirectory: true)
        try FileManager.default.createDirectory(at: graphDirectory, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.complete])
        // Apply to existing directories too; files and SQLite sidecars inherit it.
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete],
                                              ofItemAtPath: graphDirectory.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try graphDirectory.setResourceValues(values)

        let accountDigest = SHA256.hash(data: Data(accountID.utf8))
        let name = accountDigest.map { String(format: "%02x", $0) }.joined() + ".sqlite"
        let path = graphDirectory.appendingPathComponent(name).path
        let derived = HKDF<SHA256>.deriveKey(inputKeyMaterial: dek, salt: Data(accountDigest),
            info: Data("argo.knowledge-graph.sqlcipher.v1".utf8), outputByteCount: 32)
        let key = OneShotGraphKey(derived.withUnsafeBytes { Data($0) })

        let cancellation = self.cancellation
        var configuration = Configuration()
        configuration.prepareDatabase { db in
            guard let version = try String.fetchOne(db, sql: "PRAGMA cipher_version"), !version.isEmpty else {
                throw GraphDatabaseError.cipherUnavailable
            }
            try key.apply(to: db)
            sqlite3_progress_handler(db.sqliteConnection, 1000, { context in
                guard let context else { return 1 }
                return Unmanaged<GraphCancellationGate>.fromOpaque(context)
                    .takeUnretainedValue().shouldInterrupt() ? 1 : 0
            }, Unmanaged.passUnretained(cancellation).toOpaque())
            // Force authentication of an existing file before it can be used.
            _ = try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master")
        }
        self.queue = try DatabaseQueue(path: path, configuration: configuration)
        if FileManager.default.fileExists(atPath: path) {
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: path)
        }
        self.lockObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }
    }

    deinit {
        if let lockObserver { NotificationCenter.default.removeObserver(lockObserver) }
    }

    func query(_ sql: String, arguments: [GraphSQLValue] = [], rowLimit: Int = 1_000,
               byteLimit: Int = 4 * 1_024 * 1_024) async throws -> [[GraphSQLValue]] {
        guard (1...10_000).contains(rowLimit), (1...(16 * 1_024 * 1_024)).contains(byteLimit) else {
            throw GraphDatabaseError.resultLimitExceeded
        }
        guard graphAllowsSQL(sql, readOnly: true) else { throw GraphDatabaseError.unsupportedSQL }
        let current = try checkedQueue()
        let cancellation = self.cancellation
        let result = try await current.read { db in
            try cancellation.check()
            // Limit a single SQLite value before it can be materialized. The
            // aggregate, caller-selected byte limit is checked below as well.
            let priorLengthLimit = sqlite3_limit(db.sqliteConnection, SQLITE_LIMIT_LENGTH, 16 * 1_024 * 1_024)
            defer { sqlite3_limit(db.sqliteConnection, SQLITE_LIMIT_LENGTH, priorLengthLimit) }
            let statement = try db.makeStatement(sql: sql)
            guard statement.isReadonly else { throw GraphDatabaseError.unsupportedSQL }
            let cursor = try Row.fetchCursor(statement, arguments: StatementArguments(arguments.map(\.databaseValue)))
            var results: [[GraphSQLValue]] = []
            var totalBytes = 0
            while let row = try cursor.next() {
                #if DEBUG
                cancellation.hit(.afterReadRow)
                #endif
                try cancellation.check()
                guard results.count < rowLimit else { throw GraphDatabaseError.resultLimitExceeded }
                guard row.count <= 256 else { throw GraphDatabaseError.resultLimitExceeded }
                let (withRow, rowOverflow) = totalBytes.addingReportingOverflow(64)
                guard !rowOverflow, withRow <= byteLimit else { throw GraphDatabaseError.resultLimitExceeded }
                totalBytes = withRow
                var values: [GraphSQLValue] = []
                for index in 0..<row.count {
                    try cancellation.check()
                    let value = GraphSQLValue(row[index] as DatabaseValue)
                    let (next, overflow) = totalBytes.addingReportingOverflow(value.materializedByteCount)
                    guard !overflow, next <= byteLimit else { throw GraphDatabaseError.resultLimitExceeded }
                    totalBytes = next
                    values.append(value)
                }
                results.append(values)
            }
            try cancellation.check()
            return results
        }
        guard try checkedQueue() === current else { throw GraphDatabaseError.closed }
        return result
    }

    /// Executes a complete materialization batch in one transaction. The API
    /// accepts SQL and values, never a database or cursor callback.
    func execute(_ commands: [GraphSQLCommand]) async throws {
        guard commands.allSatisfy({ graphAllowsSQL($0.sql, readOnly: false) }) else {
            throw GraphDatabaseError.unsupportedSQL
        }
        let current = try checkedQueue()
        let cancellation = self.cancellation
        try await current.writeWithoutTransaction { db in
            try cancellation.check()
            try db.execute(sql: "BEGIN IMMEDIATE")
            do {
                #if DEBUG
                cancellation.hit(.beforeFirstCommand)
                #endif
                for command in commands {
                    try cancellation.check()
                    let statement = try db.makeStatement(sql: command.sql)
                    try statement.execute(arguments: StatementArguments(command.arguments.map(\.databaseValue)))
                }
                #if DEBUG
                cancellation.hit(.beforeCommit)
                #endif
                try cancellation.commit {
                    #if DEBUG
                    cancellation.hit(.afterCommitAuthorization)
                    #endif
                    try db.execute(sql: "COMMIT")
                }
            } catch {
                try? db.execute(sql: "ROLLBACK")
                throw error
            }
        }
        guard try checkedQueue() === current else { throw GraphDatabaseError.closed }
    }

    /// Idempotent. A locked database must be reopened after protected data and
    /// the correct owner's key become available again.
    func close() {
        guard let oldQueue = queue else { return }
        queue = nil
        closingQueue = oldQueue
        cancellation.requestCancellation()
        oldQueue.interrupt()
        let cancellation = self.cancellation
        closeAttempt += 1
        let attempt = closeAttempt
        // Do not wait on SQLite or the commit boundary on the main actor.
        let task = Task.detached {
            cancellation.waitForCommitBoundary()
            do { try oldQueue.close(); return nil as Error? } catch { return error }
        }
        closeTask = task
        Task { [weak self] in
            let error = await task.value
            self?.recordCloseResult(error, attempt: attempt)
        }
    }

    /// Await before treating revocation/closure as complete. Retains errors.
    @discardableResult
    func waitUntilClosed() async -> Bool {
        guard let closeTask else { return queue == nil && !closeFailed }
        let attempt = closeAttempt
        let error = await closeTask.value
        if attempt != closeAttempt { return await waitUntilClosed() }
        recordCloseResult(error, attempt: attempt)
        return error == nil
    }

    /// Keep a failed handle alive so the caller can retry after its outstanding
    /// SQLite work is resolved. Never reopen it for graph operations.
    func retryClose() async -> Bool {
        guard !retryingClose else { return await waitUntilClosed() }
        guard closeFailed, let closingQueue else { return await waitUntilClosed() }
        retryingClose = true
        defer { retryingClose = false }
        closeAttempt += 1
        let attempt = closeAttempt
        let task = Task.detached {
            do { try closingQueue.close(); return nil } catch { return error }
        } as Task<Error?, Never>
        closeTask = task
        let error = await task.value
        recordCloseResult(error, attempt: attempt)
        return error == nil
    }

    private func recordCloseResult(_ error: Error?, attempt: Int) {
        guard attempt == closeAttempt else { return }
        closeError = error
        closeFailed = error != nil
        if error == nil { closingQueue = nil }
    }

    private func checkedQueue() throws -> DatabaseQueue {
        guard protectedDataAvailable() else {
            close()
            throw GraphDatabaseError.protectedDataUnavailable
        }
        guard currentAccountID() == accountID, keys.ownerID == accountID,
              keys.generation == generation else {
            close()
            throw GraphDatabaseError.accountUnavailable
        }
        guard let queue else { throw GraphDatabaseError.closed }
        return queue
    }

    fileprivate func validateForInstallation() throws {
        _ = try checkedQueue()
    }

    func isBound(to ticket: GraphPublicationTicket) -> Bool {
        ticket.belongs(to: accountID, keyGeneration: generation)
    }

    #if DEBUG
    func onNextSQLiteProgress(_ probe: @escaping @Sendable () -> Void) {
        cancellation.setProbe(probe)
    }
    func setTestHook(_ stage: GraphTestStage, _ hook: @escaping @Sendable () -> Void) {
        cancellation.setHook(stage, hook)
    }
    #endif
}

/// Owns at most one graph handle for a signed-in session. Account changes are
/// delivered separately from asynchronous profile and key enrollment work.
@MainActor
final class GraphDatabaseLifecycle {
    private(set) var current: GraphDatabase?
    private(set) var closeFailed = false
    private var failedHandles: [GraphDatabase] = []
    private var retirements: [(id: UUID, task: Task<Bool, Never>)] = []
    private var revision = UUID()

    private func retire(_ graph: GraphDatabase) {
        graph.close()
        let task = Task { [weak self] in
            let closed = await graph.waitUntilClosed()
            if !closed {
                self?.closeFailed = true
                self?.failedHandles.append(graph)
            }
            return closed
        }
        retirements.append((UUID(), task))
    }

    func install(_ graph: GraphDatabase) async throws {
        revision = UUID()
        let expectedRevision = revision
        if current !== graph, let current {
            retire(current)
            self.current = nil
        }
        guard await waitUntilRetired() else {
            if current !== graph { retire(graph) }
            throw GraphDatabaseError.closeFailed
        }
        guard revision == expectedRevision else {
            if current !== graph { retire(graph) }
            throw GraphDatabaseError.accountUnavailable
        }
        // A graph constructed before a sign-out must not be installed after
        // the auth stream has already delivered its invalidation event.
        do { try graph.validateForInstallation() } catch {
            if current !== graph { retire(graph) }
            throw error
        }
        current = graph
    }

    func accountChanged(_ accountID: String?) {
        revision = UUID()
        guard let current, current.accountID != accountID else { return }
        retire(current)
        self.current = nil
    }

    func close() {
        revision = UUID()
        if let current { retire(current) }
        current = nil
    }

    /// A caller may await this after sign-out/lock to know whether every
    /// scheduled retirement actually closed. New work is rejected immediately.
    func waitUntilRetired() async -> Bool {
        var succeeded = true
        while let retirement = retirements.first {
            let closed = await retirement.task.value
            retirements.removeAll { $0.id == retirement.id }
            succeeded = succeeded && closed
        }
        return succeeded && !closeFailed
    }

    func retryFailedClosures() async -> Bool {
        let snapshot = failedHandles
        for graph in snapshot {
            if await graph.retryClose() { failedHandles.removeAll { $0 === graph } }
        }
        closeFailed = !failedHandles.isEmpty
        return !closeFailed
    }
}
