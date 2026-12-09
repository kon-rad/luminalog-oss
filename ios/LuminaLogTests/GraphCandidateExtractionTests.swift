import Foundation
import XCTest
@testable import LuminaLog

@MainActor
private final class CandidateExtractorStub: UserFactExtracting {
    var requests: [UserFactsRequest] = []
    var reply: (UserFactsRequest) throws -> UserFactsResponse
    init(reply: @escaping (UserFactsRequest) throws -> UserFactsResponse) { self.reply = reply }
    func extractUserFacts(_ request: UserFactsRequest) async throws -> UserFactsResponse {
        requests.append(request)
        return try reply(request)
    }
}

@MainActor
final class GraphCandidateExtractionTests: XCTestCase {
    private func episode(kind: MemorySourceKind = .journal) -> MemoryEpisode {
        .init(ref: EvidenceRef(kind: kind, id: "entry"), date: Date(timeIntervalSince1970: 1_800_000_000),
              stamp: 100, title: "stale title", text: "stale cached body", beats: [])
    }

    func testOptInRequestUsesVerifiedBodyAndPersistsOnlyValidatedSuggestions() async throws {
        let source = try GraphEvidenceSource.make(sourceID: "journal:entry", passages: [.init(id: "body", text: "Maya started Garden")], generation: 1)
        var saved: GraphCandidateRecord?
        let extractor = CandidateExtractorStub { request in
            let entry = try XCTUnwrap(request.entries.first)
            let record = GraphCandidateRecord(version: 1, sourceID: entry.id, sourceRevision: try XCTUnwrap(entry.sourceRevision),
                sourceDigest: try XCTUnwrap(entry.sourceDigest), mentions: [.init(id: "m1", kind: .person, surface: "Maya", excerpt: "Maya started Garden")], relationships: [])
            return UserFactsResponse(ops: [], model: "fixture", graphCandidates: [record])
        }
        let worker = GraphCandidateExtraction(extractor: extractor, read: { _ in source },
            load: { _, _ in nil }, save: { value, _, check in try check(); saved = value })
        let extracted = try await worker.extract(episode: episode()) {}
        XCTAssertTrue(extracted)
        let request = try XCTUnwrap(extractor.requests.first)
        XCTAssertEqual(request.includeGraphCandidates, true)
        XCTAssertEqual(request.entries.first?.text, "Maya started Garden")
        XCTAssertEqual(request.entries.first?.sourceDigest, source.digest)
        XCTAssertEqual(saved?.mentions.first?.surface, "Maya")
    }

    func testRevokedPermissionAfterModelResponsePreventsSave() async throws {
        let source = try GraphEvidenceSource.make(sourceID: "journal:entry", passages: [.init(id: "body", text: "Maya started Garden")], generation: 1)
        var allowed = true
        var saved = false
        let extractor = CandidateExtractorStub { _ in allowed = false; return UserFactsResponse(ops: [], model: "fixture", graphCandidates: []) }
        let worker = GraphCandidateExtraction(extractor: extractor, read: { _ in source }, load: { _, _ in nil },
            save: { _, _, _ in saved = true })
        do {
            _ = try await worker.extract(episode: episode()) { if !allowed { throw GraphCandidateError.staleSession } }
            XCTFail("Revoked access saved a suggestion")
        } catch { }
        XCTAssertFalse(saved)
    }

    func testNonJournalAndUnadvertisedServerResponseFailClosed() async throws {
        let source = try GraphEvidenceSource.make(sourceID: "journal:entry", passages: [.init(id: "body", text: "Maya started Garden")], generation: 1)
        let extractor = CandidateExtractorStub { _ in UserFactsResponse(ops: [], model: "old server") }
        var saved = false
        let worker = GraphCandidateExtraction(extractor: extractor, read: { _ in source }, load: { _, _ in nil },
            save: { _, _, _ in saved = true })
        do { _ = try await worker.extract(episode: episode(kind: .textChat)) {}; XCTFail("Chat should be gated") } catch { }
        do { _ = try await worker.extract(episode: episode()) {}; XCTFail("Old server must fail closed") } catch { }
        XCTAssertFalse(saved)
    }
    func testAttemptIsCountedBeforeFailedModelCallAndStampDoesNotChangeLocator() async throws {
        enum Failure: Error { case model }
        let source = try GraphEvidenceSource.make(sourceID: "journal:entry", passages: [.init(id: "body", text: "Maya started Garden")], generation: 1)
        let extractor = CandidateExtractorStub { _ in throw Failure.model }
        let worker = GraphCandidateExtraction(extractor: extractor, read: { _ in source }, load: { _, _ in nil }, save: { _, _, _ in })
        var attempts = 0
        let first = episode()
        let changedStamp = MemoryEpisode(ref: first.ref, date: first.date, stamp: first.stamp + 1,
                                         title: first.title, text: first.text, beats: first.beats)
        for item in [first, changedStamp] {
            do { _ = try await worker.extract(episode: item, onAttempt: { attempts += 1 }) {}; XCTFail("Expected model failure") } catch { }
        }
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(extractor.requests.map { $0.entries[0].sourceRevision }, [GraphCandidateExtraction.extractionVersion, GraphCandidateExtraction.extractionVersion])
        XCTAssertEqual(extractor.requests.map { $0.entries[0].sourceDigest }, [source.digest, source.digest])
    }

    func testCandidateTransactionRejectsCacheOrPendingWrites() throws {
        XCTAssertNoThrow(try GraphCandidateRepository.requireConfirmedMetadata(isFromCache: false, hasPendingWrites: false))
        for metadata in [(true, false), (false, true), (true, true)] {
            XCTAssertThrowsError(try GraphCandidateRepository.requireConfirmedMetadata(isFromCache: metadata.0, hasPendingWrites: metadata.1)) {
                XCTAssertEqual($0 as? GraphCandidateError, .unavailable)
            }
        }
    }

    func testVerifiedGenerationIsBoundLocallyAndMissingGenerationFailsClosed() async throws {
        let source = try GraphEvidenceSource.make(sourceID: "journal:entry", passages: [.init(id: "body", text: "Maya started Garden")], generation: 7)
        let noGeneration = try GraphEvidenceSource.make(sourceID: "journal:entry", passages: [.init(id: "body", text: "Maya started Garden")])
        var saved: GraphCandidateRecord?
        let extractor = CandidateExtractorStub { _ in UserFactsResponse(ops: [], model: "fixture", graphCandidates: []) }
        let worker = GraphCandidateExtraction(extractor: extractor, read: { _ in source }, load: { _, _ in nil },
            save: { record, candidateSource, _ in
                XCTAssertEqual(candidateSource.sourceGeneration, 7)
                saved = record
            })
        _ = try await worker.extract(episode: episode()) {}
        XCTAssertEqual(saved?.sourceGeneration, 7)
        let unavailable = GraphCandidateExtraction(extractor: extractor, read: { _ in noGeneration }, load: { _, _ in nil }, save: { _, _, _ in XCTFail("unverified source saved") })
        do { _ = try await unavailable.extract(episode: episode()) {}; XCTFail("missing generation accepted") } catch { }
    }

}
