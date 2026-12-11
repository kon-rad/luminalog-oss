import Foundation
import XCTest
@testable import LuminaLog

@MainActor
final class PersonalWikiTests: XCTestCase {
    private func fixture() -> PersonalWikiSnapshot {
        let source = PersonalWikiSnapshot.Source(id: "journal:one", revision: "r1", title: "First entry",
                                                 excerpt: "A short excerpt.", fullText: "The full private entry.")
        let fact = PersonalWikiSnapshot.Fact(id: "fact-1", statement: "Started a garden", status: .current,
                                             validFrom: nil, validTo: nil, sourceIDs: [source.id])
        let rejected = PersonalWikiSnapshot.Fact(id: "fact-2", statement: "rejected secret", status: .rejected,
                                                 validFrom: nil, validTo: nil, sourceIDs: ["missing"])
        return PersonalWikiSnapshot(identity: .init(accountID: "synthetic-account", keyGeneration: UUID(), revision: "7"),
            pages: [
                .init(entityID: "person-1", title: "Maya", facts: [fact, rejected], relatedEntityIDs: ["person-2"], ownerNotes: ""),
                .init(entityID: "person-2", title: "Maya", facts: [], relatedEntityIDs: [], ownerNotes: "")
            ], sources: [source, .init(id: "unused", revision: "r1", title: "Unused", excerpt: "unused secret", fullText: nil)])
    }

    func testCompileUsesStableDistinctPathsAndOnlyEligibleSources() throws {
        let documents = try PersonalWikiCompiler().compile(fixture())
        let pages = documents.filter { $0.relativePath.hasPrefix("pages/") }
        XCTAssertEqual(pages.count, 2)
        XCTAssertNotEqual(pages[0].relativePath, pages[1].relativePath)
        let combined = documents.map(\.markdown).joined(separator: "\n")
        XCTAssertTrue(combined.contains("Started a garden"))
        XCTAssertTrue(combined.contains("A short excerpt."))
        XCTAssertFalse(combined.contains("The full private entry."))
        XCTAssertFalse(combined.contains("rejected secret"))
        XCTAssertFalse(combined.contains("unused secret"))
        XCTAssertEqual(documents.filter { $0.relativePath.hasPrefix("sources/") }.count, 1)
        XCTAssertEqual(documents, try PersonalWikiCompiler().compile(fixtureWithIdentity(fixture())))
    }

    func testExplicitFullSourceSelectionAndMissingEvidenceFailClosed() throws {
        let original = fixture()
        let full = try PersonalWikiCompiler().compile(original, sourceScope: .fullSources)
        XCTAssertTrue(full.contains { $0.markdown.contains("The full private entry.") })
        let withoutSource = PersonalWikiSnapshot(identity: original.identity, pages: original.pages, sources: [])
        XCTAssertThrowsError(try PersonalWikiCompiler().compile(withoutSource)) {
            XCTAssertEqual($0 as? PersonalWikiError, .missingSource)
        }
        let withoutFull = PersonalWikiSnapshot.Source(id: "journal:one", revision: "r1", title: "One", excerpt: "x", fullText: nil)
        let missingFull = PersonalWikiSnapshot(identity: original.identity, pages: original.pages, sources: [withoutFull])
        XCTAssertThrowsError(try PersonalWikiCompiler().compile(missingFull, sourceScope: .fullSources)) {
            XCTAssertEqual($0 as? PersonalWikiError, .missingFullSource)
        }
    }

    func testSinglePageShareContainsItsSourcesWithoutExternalWikiPaths() throws {
        let markdown = try PersonalWikiCompiler().compileSinglePage(fixture(), entityID: "person-1")
        XCTAssertTrue(markdown.contains("A short excerpt."))
        XCTAssertTrue(markdown.contains("](#source-s-"))
        XCTAssertFalse(markdown.contains("../sources/"))
        XCTAssertFalse(markdown.contains("The full private entry."))
    }

    func testUnverifiedOwnerNotesCannotBePublishedOrExported() throws {
        let snapshot = fixture()
        let page = snapshot.pages[0]
        let withNote = PersonalWikiSnapshot(identity: snapshot.identity,
            pages: [.init(entityID: page.entityID, title: page.title, facts: page.facts,
                          relatedEntityIDs: page.relatedEntityIDs, ownerNotes: "Private owner note")],
            sources: snapshot.sources)
        XCTAssertThrowsError(try PersonalWikiCompiler().compile(withNote)) {
            XCTAssertEqual($0 as? PersonalWikiError, .unverifiedOwnerNotes)
        }
    }

    func testExportCreatesRelativeLinksAndNeverOverwrites() async throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let destination = parent.appendingPathComponent("Wiki", isDirectory: true)
        let snapshot = fixture()
        _ = try await PersonalWikiExporter().export(snapshot, to: destination, withCurrent: { _, apply in try apply() }) { identity in
            XCTAssertEqual(identity, snapshot.identity)
        }
        let index = try String(contentsOf: destination.appendingPathComponent("index.md"), encoding: .utf8)
        let files = try FileManager.default.contentsOfDirectory(atPath: destination.appendingPathComponent("pages").path)
        XCTAssertEqual(files.count, 2)
        for file in files { XCTAssertTrue(index.contains("pages/\(file)")) }
        let pages = try files.map { try String(contentsOf: destination.appendingPathComponent("pages/\($0)"), encoding: .utf8) }
        let sources = try FileManager.default.contentsOfDirectory(atPath: destination.appendingPathComponent("sources").path)
        XCTAssertTrue(pages.contains { $0.contains("../sources/\(sources[0])") })
        do {
            _ = try await PersonalWikiExporter().export(snapshot, to: destination, withCurrent: { _, apply in try apply() }) { _ in }
            XCTFail("Existing destination was overwritten")
        } catch {
            XCTAssertEqual(error as? PersonalWikiError, .destinationExists)
        }
    }

    func testExportAbortsIfSnapshotChangesDuringStaging() async throws {
        enum Changed: Error { case changed }
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }
        var checks = 0
        do {
            _ = try await PersonalWikiExporter().export(fixture(), to: destination, withCurrent: { _, apply in try apply() }) { _ in
                checks += 1
                if checks == 4 { throw Changed.changed }
            }
            XCTFail("Changed snapshot was exported")
        } catch Changed.changed { } catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testFailedStagingCleanupIsReportedAndCanBeRetried() async throws {
        enum Failure: Error { case changed, removal }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var failRemoval = true
        let exporter = PersonalWikiExporter(temporaryRoot: root) { url in
            if failRemoval { throw Failure.removal }
            try FileManager.default.removeItem(at: url)
        }
        var checks = 0
        do {
            _ = try await exporter.export(fixture(), to: root.appendingPathComponent("export"), withCurrent: { _, apply in try apply() }) { _ in
                checks += 1
                if checks == 4 { throw Failure.changed }
            }
            XCTFail("Changed snapshot was exported")
        } catch {
            XCTAssertEqual(error as? PersonalWikiError, .cleanupRequired)
        }
        XCTAssertEqual(exporter.pendingCleanup.count, 1)
        failRemoval = false
        XCTAssertTrue(try exporter.recoverAbandonedStaging().isEmpty)
        XCTAssertTrue(exporter.pendingCleanup.isEmpty)
    }

    func testReentrantInvalidationAfterRenameRemovesExportAndCanRetryCleanup() async throws {
        enum Failure: Error { case invalidated, removal }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("export")
        var failRemoval = true
        let exporter = PersonalWikiExporter(temporaryRoot: root) { url in
            if failRemoval { throw Failure.removal }
            try FileManager.default.removeItem(at: url)
        }
        do {
            _ = try await exporter.export(fixture(), to: destination, withCurrent: { _, apply in
                try apply()
                throw Failure.invalidated
            }) { _ in }
            XCTFail("Invalidated publication succeeded")
        } catch { XCTAssertEqual(error as? PersonalWikiError, .cleanupRequired) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertTrue(exporter.pendingCleanup.contains(destination))
        failRemoval = false
        XCTAssertTrue(try exporter.recoverAbandonedStaging().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    private func fixtureWithIdentity(_ snapshot: PersonalWikiSnapshot) -> PersonalWikiSnapshot {
        PersonalWikiSnapshot(identity: snapshot.identity, pages: snapshot.pages, sources: snapshot.sources)
    }
}
