import CryptoKit
import Foundation
import XCTest
@testable import LuminaLog

private final class GraphImportSecrets: SecretStore {
    private var values: [String: Data] = [:]
    func data(for account: String) -> Data? { values[account] }
    func set(_ data: Data, for account: String) { values[account] = data }
    func remove(for account: String) { values.removeValue(forKey: account) }
}

@MainActor
final class GraphMaterializerTests: XCTestCase {
    private func fixture() -> UserFact {
        let date = Date(timeIntervalSince1970: 1_780_000_000)
        return UserFact(id: "fact-1", category: .person, subject: "Maya", statement: "Maya is your friend.",
            status: .rejected, origin: .user, userAuthored: true,
            evidence: ["legacy-entry", "call:call-1", "chat:chat-1", "lifeStory:interview-1"],
            firstObservedAt: date, lastConfirmedAt: date, validFrom: date,
            validTo: date.addingTimeInterval(60), supersededBy: "fact-2",
            proposal: UserFactProposal(kind: .update, statement: "A corrected statement.", validTo: nil,
                                       reason: "Owner review", evidence: ["journal:legacy-entry"]),
            createdAt: date, updatedAt: date, model: "fixture-model", promptVersion: 3,
            memoryKind: .episodic, importance: 8,
            beatLinks: [FactBeatLink(entryId: "legacy-entry", beatId: "beat-1", beatText: "A synthetic beat")])
    }

    private func withDatabase(_ body: (GraphDatabase, GraphMaterializer) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: GraphImportSecrets())
        keys.install(dek: SymmetricKey(size: .bits256), userId: "alice")
        let database = try GraphDatabase(accountID: "alice", keys: keys, currentAccountID: { "alice" },
                                         directory: directory, protectedDataAvailable: { true })
        try await GraphSchema.migrate(database)
        try await GraphSchema.migrate(database)
        try await body(database, GraphMaterializer(database: database))
        database.close()
        _ = await database.waitUntilClosed()
    }

    func testImportPreservesAllFactFieldsAndLegacyEvidence() async throws {
        try await withDatabase { database, materializer in
            let original = fixture()
            let page = GraphFactImportPage(stream: GraphMaterializer.userFactsStream, expectedCursor: "", nextCursor: "p1", changes: [.upsert(original, revision: 10)])
            try await materializer.apply(page)
            let restored = try await materializer.fact(id: original.id)
            XCTAssertEqual(restored, original)
            let refs = try await database.query("SELECT source_kind, source_id, raw_ref FROM graph_import_evidence WHERE fact_id = ? ORDER BY ordinal", arguments: [.text(original.id)])
            XCTAssertEqual(refs, [
                [.text("journal"), .text("legacy-entry"), .text("legacy-entry")],
                [.text("voiceCall"), .text("call-1"), .text("call:call-1")],
                [.text("textChat"), .text("chat-1"), .text("chat:chat-1")],
                [.text("lifeStory"), .text("interview-1"), .text("lifeStory:interview-1")]
            ])
            let beats = try await database.query("SELECT entry_id, beat_id, beat_text FROM graph_import_beats WHERE fact_id = ?", arguments: [.text(original.id)])
            XCTAssertEqual(beats, [[.text("legacy-entry"), .text("beat-1"), .text("A synthetic beat")]])
            try await materializer.apply(page) // exact replay, including normalized evidence, is a no-op
            let count = try await database.query("SELECT count(*) FROM graph_import_evidence WHERE fact_id = ?", arguments: [.text(original.id)])
            XCTAssertEqual(count, [[.integer(4)]])
        }
    }

    func testStaleChangesCannotResurrectDeletedFactsAndCursorAdvancesAtomically() async throws {
        try await withDatabase { database, materializer in
            let fact = fixture()
            try await materializer.apply(GraphFactImportPage(stream: GraphMaterializer.userFactsStream, expectedCursor: "", nextCursor: "p1", changes: [.upsert(fact, revision: 10)]))
            try await materializer.apply(GraphFactImportPage(stream: GraphMaterializer.userFactsStream, expectedCursor: "p1", nextCursor: "p2", changes: [.delete(id: fact.id, revision: 12)]))
            try await materializer.apply(GraphFactImportPage(stream: GraphMaterializer.userFactsStream, expectedCursor: "p2", nextCursor: "p3", changes: [.upsert(fact, revision: 11)]))
            let deleted = try await materializer.fact(id: fact.id)
            XCTAssertNil(deleted)
            let evidence = try await database.query("SELECT count(*) FROM graph_import_evidence WHERE fact_id = ?", arguments: [.text(fact.id)])
            XCTAssertEqual(evidence, [[.integer(0)]])
            let row = try await database.query("SELECT cursor FROM graph_import_state WHERE stream = ?", arguments: [.text(GraphMaterializer.userFactsStream)])
            XCTAssertEqual(row, [[.text("p3")]])
        }
    }

    func testConflictingRevisionOrCursorRollsBackWholePage() async throws {
        try await withDatabase { database, materializer in
            let original = fixture()
            try await materializer.apply(GraphFactImportPage(stream: GraphMaterializer.userFactsStream, expectedCursor: "", nextCursor: "p1", changes: [.upsert(original, revision: 10)]))
            var altered = original
            altered.statement = "different payload with identical revision"
            do {
                try await materializer.apply(GraphFactImportPage(stream: GraphMaterializer.userFactsStream, expectedCursor: "p1", nextCursor: "p2", changes: [.upsert(altered, revision: 10)]))
                XCTFail("ambiguous same-revision change must fail")
            } catch { }
            let afterConflict = try await materializer.fact(id: original.id)
            XCTAssertEqual(afterConflict, original)
            let cursor = try await database.query("SELECT cursor FROM graph_import_state WHERE stream = ?", arguments: [.text(GraphMaterializer.userFactsStream)])
            XCTAssertEqual(cursor, [[.text("p1")]])
            do {
                try await materializer.apply(GraphFactImportPage(stream: GraphMaterializer.userFactsStream, expectedCursor: "stale", nextCursor: "p3", changes: [.delete(id: original.id, revision: 20)]))
                XCTFail("stale cursor must fail")
            } catch { }
            let afterStaleCursor = try await materializer.fact(id: original.id)
            XCTAssertEqual(afterStaleCursor, original)
        }
    }
}
