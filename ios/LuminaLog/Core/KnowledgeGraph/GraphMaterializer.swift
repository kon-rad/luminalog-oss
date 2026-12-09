import CryptoKit
import Foundation

/// Revisions must come from an authoritative, ordered source. A Firestore
/// snapshot without durable per-record revisions cannot be passed off as one.
enum GraphFactChange: Sendable {
    case upsert(UserFact, revision: Int64)
    case delete(id: String, revision: Int64)
}

struct GraphFactImportPage: Sendable {
    let stream: String
    /// Empty for a new stream; otherwise the preceding committed cursor.
    let expectedCursor: String
    let nextCursor: String
    let changes: [GraphFactChange]
}

enum GraphMaterializerError: Error, Equatable {
    case invalidPage
    case pageTooLarge
    case corruptRecord
}

/// A portable, lossless representation of the decrypted UserFact. It stays
/// within the account's SQLCipher index and is never logged or sent elsewhere.
struct GraphStoredFact: Codable {
    let id: String
    let category: UserFactCategory
    let subject: String
    let statement: String
    let status: UserFactStatus
    let origin: UserFactOrigin
    let userAuthored: Bool
    let evidence: [String]
    let firstObservedAt: Date
    let lastConfirmedAt: Date
    let validFrom: Date?
    let validTo: Date?
    let supersededBy: String?
    let proposal: UserFactProposal?
    let createdAt: Date
    let updatedAt: Date
    let model: String
    let promptVersion: Int
    let memoryKind: UserFactMemoryKind
    let importance: Int
    let beatLinks: [FactBeatLink]

    init(_ fact: UserFact) {
        id = fact.id; category = fact.category; subject = fact.subject; statement = fact.statement
        status = fact.status; origin = fact.origin; userAuthored = fact.userAuthored
        evidence = fact.evidence; firstObservedAt = fact.firstObservedAt
        lastConfirmedAt = fact.lastConfirmedAt; validFrom = fact.validFrom; validTo = fact.validTo
        supersededBy = fact.supersededBy; proposal = fact.proposal; createdAt = fact.createdAt
        updatedAt = fact.updatedAt; model = fact.model; promptVersion = fact.promptVersion
        memoryKind = fact.memoryKind; importance = fact.importance; beatLinks = fact.beatLinks
    }

    var fact: UserFact {
        UserFact(id: id, category: category, subject: subject, statement: statement, status: status,
                 origin: origin, userAuthored: userAuthored, evidence: evidence,
                 firstObservedAt: firstObservedAt, lastConfirmedAt: lastConfirmedAt,
                 validFrom: validFrom, validTo: validTo, supersededBy: supersededBy,
                 proposal: proposal, createdAt: createdAt, updatedAt: updatedAt,
                 model: model, promptVersion: promptVersion, memoryKind: memoryKind,
                 importance: importance, beatLinks: beatLinks)
    }
}

/// Complete snapshot encoding; source metadata is retained for consumers and
/// full documents are decoded before a snapshot may be published.
struct GraphFactsSnapshot: Codable {
    let facts: [GraphStoredFact]
}

enum GraphFactsSnapshotCodec {
    static func encode(_ facts: [UserFact]) throws -> Data {
        guard Set(facts.map(\.id)).count == facts.count else { throw GraphMaterializerError.invalidPage }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(GraphFactsSnapshot(facts: facts.sorted { $0.id < $1.id }.map(GraphStoredFact.init)))
    }

    static func decode(_ data: Data) throws -> [UserFact] {
        let values = try JSONDecoder().decode(GraphFactsSnapshot.self, from: data).facts.map(\.fact)
        guard Set(values.map(\.id)).count == values.count, values.allSatisfy({ !$0.id.isEmpty }) else {
            throw GraphMaterializerError.corruptRecord
        }
        return values
    }
}

private struct GraphDigestChange: Codable {
    let id: String
    let revision: Int64
    let deleted: Bool
    let payload: Data?
}
private struct GraphDigestPage: Codable {
    let stream: String
    let expectedCursor: String
    let nextCursor: String
    let changes: [GraphDigestChange]
}

/// Imports explicitly versioned fact changes into a rebuildable index.
/// A page's rows, affected page invalidations and cursor are one transaction.
/// Neither missing facts nor decoding failures are interpreted as deletions.
@MainActor
final class GraphMaterializer {
    static let userFactsStream = "userFacts"
    private let database: GraphDatabase
    init(database: GraphDatabase) { self.database = database }

    func apply(_ page: GraphFactImportPage) async throws {
        guard page.stream == Self.userFactsStream, !page.nextCursor.isEmpty,
              page.expectedCursor != page.nextCursor else {
            throw GraphMaterializerError.invalidPage
        }
        guard page.changes.count <= 500 else { throw GraphMaterializerError.pageTooLarge }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var digestChanges: [GraphDigestChange] = []
        var facts: [String: UserFact] = [:]
        var ids = Set<String>()
        var referenceCount = 0
        for change in page.changes {
            let id: String
            let revision: Int64
            let deleted: Bool
            let payload: Data?
            switch change {
            case .upsert(let fact, let sourceRevision):
                let count = fact.evidence.count + fact.beatLinks.count
                guard count <= 512, referenceCount <= 2_048 - count else { throw GraphMaterializerError.pageTooLarge }
                referenceCount += count
                id = fact.id; revision = sourceRevision; deleted = false
                payload = try encoder.encode(GraphStoredFact(fact))
                guard let payload, payload.count <= 256 * 1024 else { throw GraphMaterializerError.pageTooLarge }
                facts[id] = fact
            case .delete(let factID, let sourceRevision):
                id = factID; revision = sourceRevision; deleted = true; payload = nil
            }
            guard !id.isEmpty, revision >= 0, ids.insert(id).inserted else {
                throw GraphMaterializerError.invalidPage
            }
            digestChanges.append(GraphDigestChange(id: id, revision: revision, deleted: deleted, payload: payload))
        }
        let canonical = try encoder.encode(GraphDigestPage(stream: page.stream,
            expectedCursor: page.expectedCursor, nextCursor: page.nextCursor, changes: digestChanges))
        guard canonical.count <= 4 * 1024 * 1024 else { throw GraphMaterializerError.pageTooLarge }
        let digest = SHA256.hash(data: canonical).map { String(format: "%02x", $0) }.joined()
        let batchID = UUID().uuidString
        let stream = GraphSQLValue.text(page.stream)
        let expected = GraphSQLValue.text(page.expectedCursor)
        let next = GraphSQLValue.text(page.nextCursor)
        let batch = GraphSQLValue.text(batchID)
        var commands = [
            GraphSQLCommand("INSERT INTO graph_import_state (stream, cursor, last_expected, batch_digest) VALUES (?, '', '', '') ON CONFLICT(stream) DO NOTHING", [stream]),
            // Exact replays are no-ops; competing cursors and altered replays fail closed.
            GraphSQLCommand("INSERT INTO graph_import_guard (ok) SELECT CASE WHEN EXISTS (SELECT 1 FROM graph_import_state WHERE stream = ? AND (cursor = ? OR (cursor = ? AND last_expected = ? AND batch_digest = ?))) THEN 1 ELSE 0 END", [stream, expected, next, expected, .text(digest)]),
            GraphSQLCommand("DELETE FROM graph_import_guard")
        ]
        for change in digestChanges {
            let id = GraphSQLValue.text(change.id)
            let payload = change.payload.map(GraphSQLValue.blob) ?? .null
            let deleted = GraphSQLValue.integer(change.deleted ? 1 : 0)
            let revision = GraphSQLValue.integer(change.revision)
            // Equal source revisions with different contents are ambiguous, not newer.
            commands.append(GraphSQLCommand("INSERT INTO graph_import_guard (ok) SELECT CASE WHEN EXISTS (SELECT 1 FROM graph_import_facts WHERE id = ? AND revision = ? AND (deleted != ? OR payload IS NOT ?)) AND EXISTS (SELECT 1 FROM graph_import_state WHERE stream = ? AND cursor = ?) THEN 0 ELSE 1 END", [id, revision, deleted, payload, stream, expected]))
            commands.append(GraphSQLCommand("DELETE FROM graph_import_guard"))
            commands.append(GraphSQLCommand("INSERT INTO graph_import_facts (id, revision, deleted, payload, batch_id) SELECT ?, ?, ?, ?, ? WHERE EXISTS (SELECT 1 FROM graph_import_state WHERE stream = ? AND cursor = ?) ON CONFLICT(id) DO UPDATE SET revision = excluded.revision, deleted = excluded.deleted, payload = excluded.payload, batch_id = excluded.batch_id WHERE excluded.revision > graph_import_facts.revision", [id, revision, deleted, payload, batch, stream, expected]))
            let accepted: [GraphSQLValue] = [id, id, batch]
            commands.append(GraphSQLCommand("UPDATE graph_pages SET fresh = 0 WHERE id IN (SELECT page_id FROM graph_page_dependencies WHERE fact_id = ?) AND EXISTS (SELECT 1 FROM graph_import_facts WHERE id = ? AND batch_id = ?)", accepted))
            commands.append(GraphSQLCommand("DELETE FROM graph_import_evidence WHERE fact_id = ? AND EXISTS (SELECT 1 FROM graph_import_facts WHERE id = ? AND batch_id = ?)", accepted))
            commands.append(GraphSQLCommand("DELETE FROM graph_import_beats WHERE fact_id = ? AND EXISTS (SELECT 1 FROM graph_import_facts WHERE id = ? AND batch_id = ?)", accepted))
            if let fact = facts[change.id] {
                for (ordinal, raw) in fact.evidence.enumerated() {
                    let ref = EvidenceRef(encoded: raw)
                    commands.append(GraphSQLCommand("INSERT INTO graph_import_evidence (fact_id, ordinal, source_kind, source_id, raw_ref) SELECT ?, ?, ?, ?, ? WHERE EXISTS (SELECT 1 FROM graph_import_facts WHERE id = ? AND batch_id = ?)", [id, .integer(Int64(ordinal)), .text(ref.kind.rawValue), .text(ref.id), .text(raw), id, batch]))
                }
                for (ordinal, link) in fact.beatLinks.enumerated() {
                    commands.append(GraphSQLCommand("INSERT INTO graph_import_beats (fact_id, ordinal, entry_id, beat_id, beat_text) SELECT ?, ?, ?, ?, ? WHERE EXISTS (SELECT 1 FROM graph_import_facts WHERE id = ? AND batch_id = ?)", [id, .integer(Int64(ordinal)), .text(link.entryId), .text(link.beatId), .text(link.beatText), id, batch]))
                }
            }
        }
        commands.append(GraphSQLCommand("UPDATE graph_import_state SET cursor = ?, last_expected = ?, batch_digest = ? WHERE stream = ? AND cursor = ?", [next, expected, .text(digest), stream, expected]))
        try await database.execute(commands)
    }

    /// Tombstones deliberately do not return as active facts. Status `.rejected`
    /// remains stored in the payload and is returned for reconciliation.
    func fact(id: String) async throws -> UserFact? {
        let rows = try await database.query("SELECT payload FROM graph_import_facts WHERE id = ? AND deleted = 0", arguments: [.text(id)], rowLimit: 1)
        guard let row = rows.first else { return nil }
        guard row.count == 1, case .blob(let payload) = row[0] else { throw GraphMaterializerError.corruptRecord }
        let stored = try JSONDecoder().decode(GraphStoredFact.self, from: payload)
        guard stored.id == id else { throw GraphMaterializerError.corruptRecord }
        return stored.fact
    }
}
