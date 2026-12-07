import FirebaseCore
import FirebaseFirestore
import Foundation
import GRDB
import XCTest

/// Runs a named synthetic Firebase app alongside the graph cipher in one process.
/// The test host must itself be isolated from real accounts and network services.
@MainActor
final class GraphFirestoreCoexistenceTests: XCTestCase {
    func testOfflineFirestoreCacheAndCipherCanReopenTogether() async throws {
        let appName = "GraphCoexistence-" + UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(appName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("graph.sqlite").path
        let graphSecret = "synthetic-graph-secret-42b5"
        let cacheValue = "synthetic-firestore-cache-8a14"
        let documentID = UUID().uuidString
        var currentApp: FirebaseApp?
        var currentDB: Firestore?

        func makeClient() async throws -> (FirebaseApp, Firestore) {
            let options = FirebaseOptions(googleAppID: "1:1234567890:ios:1234567890abcdef", gcmSenderID: "1234567890")
            options.projectID = "demo-argo-local"
            options.apiKey = "test-only-emulator-api-key"
            FirebaseApp.configure(name: appName, options: options)
            let app = try XCTUnwrap(FirebaseApp.app(name: appName))
            currentApp = app
            let firestore = Firestore.firestore(app: app)
            currentDB = firestore
            let settings = firestore.settings
            settings.host = "127.0.0.1:19380"
            settings.isSSLEnabled = false
            firestore.settings = settings
            try await firestore.disableNetwork()
            return (app, firestore)
        }

        func cleanup() async {
            if let db = currentDB {
                try? await db.terminate()
                try? await db.clearPersistence()
            }
            if let app = currentApp { _ = await app.delete() }
            currentDB = nil
            currentApp = nil
        }

        do {
            let (app, firestore) = try await makeClient()
            var config = Configuration()
            config.prepareDatabase { try $0.usePassphrase("synthetic-graph-key") }
            do {
                let queue = try DatabaseQueue(path: path, configuration: config)
                try await queue.write { db in
                    let cipher = try String.fetchOne(db, sql: "PRAGMA cipher_version")
                    XCTAssertFalse(cipher?.isEmpty ?? true, "SQLCipher must be active")
                    try db.execute(sql: "CREATE TABLE fixture (value TEXT NOT NULL)")
                    try db.execute(sql: "INSERT INTO fixture VALUES (?)", arguments: [graphSecret])
                }
                let reference = firestore.collection("coexistenceFixtures").document(documentID)
                // setData's completion waits for the server. Observe the local cache instead.
                reference.setData(["value": cacheValue]) { _ in }
                var cached: String?
                for _ in 0..<100 {
                    if let snapshot = try? await reference.getDocument(source: .cache),
                       let value = snapshot.data()?["value"] as? String {
                        cached = value
                        break
                    }
                    try await Task.sleep(nanoseconds: 20_000_000)
                }
                XCTAssertEqual(cached, cacheValue)
                let stored = try await queue.read { try String.fetchOne($0, sql: "SELECT value FROM fixture") }
                XCTAssertEqual(stored, graphSecret)
            }
            try await firestore.terminate()
            _ = await app.delete()
            currentDB = nil
            currentApp = nil

            let (_, reopenedFirestore) = try await makeClient()
            let snapshot = try await reopenedFirestore.collection("coexistenceFixtures")
                .document(documentID).getDocument(source: .cache)
            XCTAssertEqual(snapshot.data()?["value"] as? String, cacheValue)
            let reopenedGraph = try DatabaseQueue(path: path, configuration: config)
            let reopenedValue = try await reopenedGraph.read { try String.fetchOne($0, sql: "SELECT value FROM fixture") }
            XCTAssertEqual(reopenedValue, graphSecret)
            var wrongConfig = Configuration()
            wrongConfig.prepareDatabase { try $0.usePassphrase("wrong-synthetic-key") }
            do {
                let wrong = try DatabaseQueue(path: path, configuration: wrongConfig)
                _ = try await wrong.read { try String.fetchOne($0, sql: "SELECT value FROM fixture") }
                XCTFail("Wrong graph key must be rejected")
            } catch {
                // Wrong key must not open the synthetic graph.
            }
            await cleanup()
        } catch {
            await cleanup()
            throw error
        }
    }
}
