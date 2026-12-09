import Foundation
import GRDB
import XCTest

/// Verifies the cipher linked into the actual app test host, alongside Firebase.
final class GraphCipherLinkTests: XCTestCase {
    #if targetEnvironment(simulator)
    /// Retains a synthetic snapshot so macOS's stock sqlite3 can independently
    /// attempt to open the SQLCipher database and its live WAL.
    func testSyntheticWALSnapshotAndCheckpoint() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("graph-wal-" + UUID().uuidString)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let snapshot = root.appendingPathComponent("snapshot", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        let path = source.appendingPathComponent("proof.sqlite").path
        let copy = snapshot.appendingPathComponent("proof.sqlite").path
        let secret = "synthetic-wal-" + "secret-4b760cf3"
        var config = Configuration()
        config.journalMode = .wal
        config.prepareDatabase { try $0.usePassphrase("synthetic-wal-key") }
        do {
            let queue = try DatabaseQueue(path: path, configuration: config)
            try queue.write { db in
                try db.execute(sql: "CREATE TABLE fixture (value TEXT)")
                try db.execute(sql: "INSERT INTO fixture VALUES (?)", arguments: [secret])
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: path + "-wal"))
            for suffix in ["", "-wal", "-shm"] {
                if FileManager.default.fileExists(atPath: path + suffix) {
                    try FileManager.default.copyItem(atPath: path + suffix, toPath: copy + suffix)
                }
            }
            for suffix in ["", "-wal"] {
                let bytes = try Data(contentsOf: URL(fileURLWithPath: copy + suffix))
                XCTAssertNil(bytes.range(of: Data(secret.utf8)))
            }
            try queue.writeWithoutTransaction { db in
                try db.execute(sql: "PRAGMA wal_checkpoint(FULL)")
            }
        }
        let reopened = try DatabaseQueue(path: path, configuration: config)
        XCTAssertEqual(try reopened.read { try String.fetchOne($0, sql: "SELECT value FROM fixture") }, secret)
        print("GRAPH_WAL_STOCK_SQLITE_FIXTURE=\(copy)")
    }
    #endif

    func testEncryptedDatabaseRejectsWrongAndMissingKeys() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("graph.sqlite").path
        let secret = "synthetic-graph-cipher-fixture-3dc228"

        func open(_ password: String?) throws -> DatabaseQueue {
            var config = Configuration()
            if let password {
                config.prepareDatabase { db in try db.usePassphrase(password) }
            }
            return try DatabaseQueue(path: path, configuration: config)
        }

        do {
            let queue = try open("synthetic-key")
            try queue.write { db in
                let version = try String.fetchOne(db, sql: "PRAGMA cipher_version")
                XCTAssertFalse(version?.isEmpty ?? true, "SQLCipher is not linked")
                try db.execute(sql: "CREATE TABLE fixture (value TEXT NOT NULL)")
                try db.execute(sql: "INSERT INTO fixture VALUES (?)", arguments: [secret])
            }
        }
        let contents = try Data(contentsOf: URL(fileURLWithPath: path))
        XCTAssertNil(contents.range(of: Data(secret.utf8)))
        do {
            let queue = try open("synthetic-key")
            let value = try queue.read { try String.fetchOne($0, sql: "SELECT value FROM fixture") }
            XCTAssertEqual(value, secret)
        }
        for password in ["wrong-key", nil] as [String?] {
            XCTAssertThrowsError(try open(password).read { db in
                try String.fetchOne(db, sql: "SELECT value FROM fixture")
            })
        }
    }
}
