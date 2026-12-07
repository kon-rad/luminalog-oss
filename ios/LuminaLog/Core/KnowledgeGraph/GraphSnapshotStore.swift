import Foundation
import UIKit

struct GraphPublicationIdentity: Equatable {
    let accountID: String
    let keyGeneration: UUID
}

/// Opaque scope for one graph session, not a database revision or owner write.
struct GraphPublicationTicket: Equatable {
    fileprivate let identity: GraphPublicationIdentity
    fileprivate let epoch: UUID
    /// Storage scope only. It is not an authorization credential.
    var storageEpoch: String { epoch.uuidString }

    func belongs(to accountID: String, keyGeneration: UUID) -> Bool {
        identity.accountID == accountID && identity.keyGeneration == keyGeneration
    }
}

enum GraphPublicationError: Error, Equatable {
    case unavailable
    case stale
}

struct GraphSnapshotMutation {
    fileprivate let id: UUID
    fileprivate let sourceVersion: UUID
    var sourceScope: UUID { sourceVersion }
}

/// Authorizes a synchronous publication on the main actor after the producing
/// task has completed. Staged work from an older observed session cannot
/// publish, even if the same account signs in again.
///
/// This cannot observe Firebase's private mutation before its asynchronous
/// listener fires. Consumers must separately clear already-published values on
/// lock/sign-out and must not suspend between this check and applying a value.
@MainActor
final class GraphPublicationAuthority {
    private let currentIdentity: @MainActor () -> GraphPublicationIdentity?
    private var active: GraphPublicationTicket?
    private var snapshotMutationVersion = UUID()
    private var sourceVersion = UUID()
    private var snapshotMutations: Set<UUID> = []
    private var sourceDirty = false
    private var lockObserver: NSObjectProtocol?

    init(currentIdentity: @escaping @MainActor () -> GraphPublicationIdentity?) {
        self.currentIdentity = currentIdentity
        lockObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.invalidate() }
        }
    }

    deinit {
        if let lockObserver { NotificationCenter.default.removeObserver(lockObserver) }
    }

    /// Start only after the owner and their unlocked key are available. Calling
    /// again creates a new epoch and invalidates outstanding work.
    func beginSession() throws -> GraphPublicationTicket {
        guard let identity = currentIdentity(), !identity.accountID.isEmpty else {
            invalidate()
            throw GraphPublicationError.unavailable
        }
        let ticket = GraphPublicationTicket(identity: identity, epoch: UUID())
        snapshotMutationVersion = UUID()
        sourceVersion = UUID()
        snapshotMutations.removeAll()
        sourceDirty = false
        active = ticket
        return ticket
    }

    /// Called when the app observes an auth transition. A delayed notification
    /// may invalidate a newer session, but can never reactivate an old one.
    func accountChanged(_ accountID: String?) {
        guard let active, active.identity.accountID != accountID else { return }
        invalidate()
    }

    func invalidate() {
        active = nil
        snapshotMutationVersion = UUID()
        sourceVersion = UUID()
        snapshotMutations.removeAll()
        sourceDirty = false
    }

    func validate(_ ticket: GraphPublicationTicket) throws {
        guard active == ticket, currentIdentity() == ticket.identity else {
            throw GraphPublicationError.stale
        }
    }

    /// Root/source mutations invalidate reads before their first suspension.
    fileprivate func beginSnapshotMutation(_ ticket: GraphPublicationTicket,
                               invalidatesSources: Bool = false) throws -> GraphSnapshotMutation {
        try validate(ticket)
        if invalidatesSources {
            sourceVersion = UUID()
            sourceDirty = true
        }
        snapshotMutationVersion = UUID()
        let token = GraphSnapshotMutation(id: UUID(), sourceVersion: sourceVersion)
        snapshotMutations.insert(token.id)
        return token
    }

    fileprivate func endSnapshotMutation(_ token: GraphSnapshotMutation, refreshed: Bool = false) {
        guard snapshotMutations.remove(token.id) != nil else { return }
        if refreshed && token.sourceVersion == sourceVersion { sourceDirty = false }
        snapshotMutationVersion = UUID()
    }

    fileprivate func validateSnapshotSource(_ ticket: GraphPublicationTicket, scope: UUID) throws {
        try validate(ticket)
        guard scope == sourceVersion else { throw GraphPublicationError.stale }
    }

    fileprivate func snapshotReadVersion(_ ticket: GraphPublicationTicket) throws -> UUID {
        try validate(ticket)
        guard snapshotMutations.isEmpty, !sourceDirty else { throw GraphPublicationError.stale }
        return snapshotMutationVersion
    }

    fileprivate func publishSnapshot(_ ticket: GraphPublicationTicket, readVersion: UUID,
                         apply: () -> Void) throws {
        try validate(ticket)
        guard snapshotMutations.isEmpty, !sourceDirty, readVersion == snapshotMutationVersion else {
            throw GraphPublicationError.stale
        }
        apply()
    }

    #if DEBUG
    func testBeginMutation(_ ticket: GraphPublicationTicket, invalidatesSources: Bool = false) throws -> GraphSnapshotMutation {
        try beginSnapshotMutation(ticket, invalidatesSources: invalidatesSources)
    }
    func testEndMutation(_ token: GraphSnapshotMutation, refreshed: Bool = false) {
        endSnapshotMutation(token, refreshed: refreshed)
    }
    func testReadVersion(_ ticket: GraphPublicationTicket) throws -> UUID {
        try snapshotReadVersion(ticket)
    }
    #endif
}


enum GraphSnapshotError: Error, Equatable {
    case payloadTooLarge
    case staleGeneration
    case rootConflict
    case invalidStoredValue
}

/// A source/permission generation is issued only for the session that advanced it.
struct GraphSnapshotGeneration {
    fileprivate let ticket: GraphPublicationTicket
    fileprivate let number: Int64
    fileprivate let nonce: String
    fileprivate let sourceScope: UUID
}

struct GraphSourceInvalidation {
    fileprivate let ticket: GraphPublicationTicket
    fileprivate let sourceScope: UUID
}

struct GraphStagedSnapshot {
    fileprivate let generation: GraphSnapshotGeneration
    fileprivate let revision: UUID
    fileprivate let expectedRoot: String?
}

/// Experimental synthetic snapshots inside one encrypted graph index. Session
/// epochs are never adopted across restart. Real source-change detection,
/// deletion propagation, and cleanup of obsolete encrypted blobs are not wired.
@MainActor
final class GraphSnapshotStore {
    private let database: GraphDatabase
    private let authority: GraphPublicationAuthority
    // Bound memory and SQLite value size without truncating the journal. A
    // larger snapshot fails explicitly; paged storage is required above this.
    private let maxPayloadBytes = 8 * 1_024 * 1_024
    private var preparedEpoch: String?
    #if DEBUG
    private var afterRootRead: (@MainActor () async -> Void)?
    func onNextRootRead(_ hook: @escaping @MainActor () async -> Void) { afterRootRead = hook }
    #endif

    init(database: GraphDatabase, authority: GraphPublicationAuthority) {
        self.database = database
        self.authority = authority
    }

    private func validate(_ ticket: GraphPublicationTicket) throws {
        try authority.validate(ticket)
        guard database.isBound(to: ticket) else { throw GraphPublicationError.stale }
    }

    private func prepare(for ticket: GraphPublicationTicket) async throws {
        try validate(ticket)
        if preparedEpoch == ticket.storageEpoch { return }
        try await database.execute([
            GraphSQLCommand("CREATE TABLE IF NOT EXISTS graph_snapshot_sources (epoch TEXT PRIMARY KEY NOT NULL, generation INTEGER NOT NULL, nonce TEXT NOT NULL)"),
            GraphSQLCommand("CREATE TABLE IF NOT EXISTS graph_snapshot_staged (epoch TEXT NOT NULL, revision TEXT NOT NULL, generation INTEGER NOT NULL, nonce TEXT NOT NULL, payload BLOB NOT NULL, PRIMARY KEY (epoch, revision))"),
            GraphSQLCommand("CREATE TABLE IF NOT EXISTS graph_snapshot_roots (epoch TEXT PRIMARY KEY NOT NULL, revision TEXT NOT NULL, generation INTEGER NOT NULL, nonce TEXT NOT NULL)"),
            GraphSQLCommand("INSERT INTO graph_snapshot_sources (epoch, generation, nonce) VALUES (?, 0, ?) ON CONFLICT(epoch) DO NOTHING", [.text(ticket.storageEpoch), .text("initial")])
        ])
        try validate(ticket)
        preparedEpoch = ticket.storageEpoch
    }

    /// Invoke synchronously in the app's observed source/permission callback,
    /// before scheduling any asynchronous database work.
    func sourceDidChange(for ticket: GraphPublicationTicket) throws -> GraphSourceInvalidation {
        try validate(ticket)
        let mutation = try authority.beginSnapshotMutation(ticket, invalidatesSources: true)
        authority.endSnapshotMutation(mutation)
        return GraphSourceInvalidation(ticket: ticket, sourceScope: mutation.sourceScope)
    }

    /// Call after sourceDidChange, before starting a new snapshot.
    /// The generation increment and hiding of the previous root are atomic.
    /// Concurrent advances use CAS: a losing caller must capture sources again.
    func advanceSourceGeneration(for invalidation: GraphSourceInvalidation) async throws -> GraphSnapshotGeneration {
        let ticket = invalidation.ticket
        try authority.validateSnapshotSource(ticket, scope: invalidation.sourceScope)
        let mutation = try authority.beginSnapshotMutation(ticket)
        defer { authority.endSnapshotMutation(mutation) }
        try await prepare(for: ticket)
        let epoch = GraphSQLValue.text(ticket.storageEpoch)
        let rows = try await database.query("SELECT generation, nonce FROM graph_snapshot_sources WHERE epoch = ?", arguments: [epoch], rowLimit: 1)
        try validate(ticket)
        try authority.validateSnapshotSource(ticket, scope: invalidation.sourceScope)
        guard rows.count == 1, rows[0].count == 2, case .integer(let previous) = rows[0][0],
              case .text(let previousNonce) = rows[0][1], previous < Int64.max else {
            throw GraphSnapshotError.invalidStoredValue
        }
        let next = previous + 1
        let nonce = UUID().uuidString
        try await database.execute([
            GraphSQLCommand("UPDATE graph_snapshot_sources SET generation = ?, nonce = ? WHERE epoch = ? AND generation = ? AND nonce = ?",
                            [.integer(next), .text(nonce), epoch, .integer(previous), .text(previousNonce)]),
            GraphSQLCommand("DELETE FROM graph_snapshot_roots WHERE epoch = ? AND EXISTS (SELECT 1 FROM graph_snapshot_sources WHERE epoch = ? AND generation = ? AND nonce = ?)",
                            [epoch, epoch, .integer(next), .text(nonce)])
        ])
        try validate(ticket)
        try authority.validateSnapshotSource(ticket, scope: invalidation.sourceScope)
        let confirmed = try await database.query("SELECT generation, nonce FROM graph_snapshot_sources WHERE epoch = ?", arguments: [epoch], rowLimit: 1)
        try validate(ticket)
        try authority.validateSnapshotSource(ticket, scope: invalidation.sourceScope)
        guard confirmed == [[.integer(next), .text(nonce)]] else { throw GraphSnapshotError.staleGeneration }
        return GraphSnapshotGeneration(ticket: ticket, number: next, nonce: nonce, sourceScope: invalidation.sourceScope)
    }

    func stage(_ payload: Data, for generation: GraphSnapshotGeneration) async throws -> GraphStagedSnapshot {
        guard payload.count <= maxPayloadBytes else { throw GraphSnapshotError.payloadTooLarge }
        let ticket = generation.ticket
        try authority.validateSnapshotSource(ticket, scope: generation.sourceScope)
        try await prepare(for: ticket)
        let epoch = GraphSQLValue.text(ticket.storageEpoch)
        let args: [GraphSQLValue] = [epoch, .integer(generation.number), .text(generation.nonce)]
        let state = try await database.query("SELECT generation FROM graph_snapshot_sources WHERE epoch = ? AND generation = ? AND nonce = ?", arguments: args, rowLimit: 1)
        try validate(ticket)
        try authority.validateSnapshotSource(ticket, scope: generation.sourceScope)
        guard state == [[.integer(generation.number)]] else { throw GraphSnapshotError.staleGeneration }
        let root = try await database.query("SELECT revision FROM graph_snapshot_roots WHERE epoch = ? AND generation = ? AND nonce = ?", arguments: args, rowLimit: 1)
        try validate(ticket)
        try authority.validateSnapshotSource(ticket, scope: generation.sourceScope)
        let expectedRoot: String?
        if root.isEmpty { expectedRoot = nil }
        else if root.count == 1, root[0].count == 1, case .text(let revision) = root[0][0] { expectedRoot = revision }
        else { throw GraphSnapshotError.invalidStoredValue }
        let revision = UUID()
        try await database.execute([
            GraphSQLCommand("INSERT INTO graph_snapshot_staged (epoch, revision, generation, nonce, payload) SELECT ?, ?, ?, ?, ? WHERE EXISTS (SELECT 1 FROM graph_snapshot_sources WHERE epoch = ? AND generation = ? AND nonce = ?)",
                            [epoch, .text(revision.uuidString), .integer(generation.number), .text(generation.nonce), .blob(payload)] + args)
        ])
        try validate(ticket)
        try authority.validateSnapshotSource(ticket, scope: generation.sourceScope)
        let confirmed = try await database.query("SELECT revision FROM graph_snapshot_staged WHERE epoch = ? AND revision = ?", arguments: [epoch, .text(revision.uuidString)], rowLimit: 1)
        try validate(ticket)
        try authority.validateSnapshotSource(ticket, scope: generation.sourceScope)
        guard confirmed == [[.text(revision.uuidString)]] else { throw GraphSnapshotError.staleGeneration }
        return GraphStagedSnapshot(generation: generation, revision: revision, expectedRoot: expectedRoot)
    }

    /// Root update succeeds only if both the generation and expected root still
    /// match. Races fail closed rather than replacing a newer root.
    func promote(_ staged: GraphStagedSnapshot) async throws {
        let generation = staged.generation
        let ticket = generation.ticket
        try validate(ticket)
        try authority.validateSnapshotSource(ticket, scope: generation.sourceScope)
        let mutation = try authority.beginSnapshotMutation(ticket)
        var refreshed = false
        defer { authority.endSnapshotMutation(mutation, refreshed: refreshed) }
        let epoch = GraphSQLValue.text(ticket.storageEpoch)
        let revision = GraphSQLValue.text(staged.revision.uuidString)
        let number = GraphSQLValue.integer(generation.number)
        let nonce = GraphSQLValue.text(generation.nonce)
        let expected: GraphSQLValue = staged.expectedRoot.map(GraphSQLValue.text) ?? .null
        try await database.execute([
            GraphSQLCommand("INSERT INTO graph_snapshot_roots (epoch, revision, generation, nonce) SELECT ?, ?, ?, ? WHERE EXISTS (SELECT 1 FROM graph_snapshot_staged s JOIN graph_snapshot_sources g ON s.epoch = g.epoch AND s.generation = g.generation AND s.nonce = g.nonce WHERE s.epoch = ? AND s.revision = ? AND s.generation = ? AND s.nonce = ?) AND ((? IS NULL AND NOT EXISTS (SELECT 1 FROM graph_snapshot_roots WHERE epoch = ?)) OR EXISTS (SELECT 1 FROM graph_snapshot_roots WHERE epoch = ? AND revision = ?)) ON CONFLICT(epoch) DO UPDATE SET revision = excluded.revision, generation = excluded.generation, nonce = excluded.nonce",
                            [epoch, revision, number, nonce, epoch, revision, number, nonce, expected, epoch, epoch, expected])
        ])
        try validate(ticket)
        try authority.validateSnapshotSource(ticket, scope: generation.sourceScope)
        let root = try await database.query("SELECT revision, generation, nonce FROM graph_snapshot_roots WHERE epoch = ?", arguments: [epoch], rowLimit: 1)
        try validate(ticket)
        try authority.validateSnapshotSource(ticket, scope: generation.sourceScope)
        guard root == [[revision, number, nonce]] else { throw GraphSnapshotError.rootConflict }
        refreshed = true
    }

    private func readRoot(for ticket: GraphPublicationTicket) async throws -> Data? {
        try await prepare(for: ticket)
        let result = try await database.query(
            "SELECT s.payload FROM graph_snapshot_roots r JOIN graph_snapshot_sources g ON g.epoch = r.epoch AND g.generation = r.generation AND g.nonce = r.nonce JOIN graph_snapshot_staged s ON s.epoch = r.epoch AND s.revision = r.revision AND s.generation = r.generation AND s.nonce = r.nonce WHERE r.epoch = ?",
            arguments: [.text(ticket.storageEpoch)], rowLimit: 1, byteLimit: 16 * 1_024 * 1_024)
        try validate(ticket)
        guard let row = result.first else { return nil }
        guard row.count == 1, case .blob(let payload) = row[0] else { throw GraphSnapshotError.invalidStoredValue }
        return payload
    }

    @discardableResult
    func publishRoot(for ticket: GraphPublicationTicket, apply: (Data) -> Void) async throws -> Bool {
        let readVersion = try authority.snapshotReadVersion(ticket)
        guard let payload = try await readRoot(for: ticket) else { return false }
        #if DEBUG
        if let hook = afterRootRead {
            afterRootRead = nil
            await hook()
        }
        #endif
        try authority.publishSnapshot(ticket, readVersion: readVersion) { apply(payload) }
        return true
    }
}
