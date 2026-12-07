import CryptoKit
import Foundation
import XCTest
@testable import LuminaLog

final class GraphCandidatesTests: XCTestCase {
    private let text = "Maya and Ada are working on the garden."
    private let digest = String(repeating: "a", count: 64)

    private func source(_ passages: [String]? = nil) -> GraphCandidateSource {
        GraphCandidateSource(sourceID: "chat:synthetic", revision: 123, sourceDigest: digest,
                             userPassages: passages ?? [text])
    }

    private func record() -> GraphCandidateRecord {
        GraphCandidateRecord(version: 1, sourceID: "chat:synthetic", sourceRevision: 123, sourceDigest: digest,
            mentions: [
                .init(id: "m1", kind: .person, surface: "Maya", excerpt: text),
                .init(id: "m2", kind: .person, surface: "Ada", excerpt: text)
            ], relationships: [.init(subjectID: "m1", predicate: "works with", objectID: "m2", excerpt: text)])
    }

    func testOnlyGroundedUserPassagesAreAccepted() throws {
        XCTAssertNoThrow(try GraphCandidateValidator.validate(record(), against: source()))
        XCTAssertThrowsError(try GraphCandidateValidator.validate(record(), against: source(["Unrelated user words."]))) {
            XCTAssertEqual($0 as? GraphCandidateError, .invalidMention)
        }
        // A transcript containing assistant advice is not authoritative user text.
        XCTAssertThrowsError(try GraphCandidateValidator.validate(record(), against: source([])))
    }

    func testSourceRevisionAndRelationshipEndpointsFailClosed() {
        let different = GraphCandidateSource(sourceID: "chat:synthetic", revision: 124, sourceDigest: digest, userPassages: [text])
        XCTAssertThrowsError(try GraphCandidateValidator.validate(record(), against: different)) {
            XCTAssertEqual($0 as? GraphCandidateError, .invalidSource)
        }
        let editedSameTimestamp = GraphCandidateSource(sourceID: "chat:synthetic", revision: 123,
            sourceDigest: String(repeating: "b", count: 64), userPassages: [text])
        XCTAssertThrowsError(try GraphCandidateValidator.validate(record(), against: editedSameTimestamp)) {
            XCTAssertEqual($0 as? GraphCandidateError, .invalidSource)
        }
        var bad = record()
        bad = GraphCandidateRecord(version: bad.version, sourceID: bad.sourceID, sourceRevision: bad.sourceRevision, sourceDigest: bad.sourceDigest,
            mentions: bad.mentions, relationships: [.init(subjectID: "m1", predicate: "works with", objectID: "invented", excerpt: text)])
        XCTAssertThrowsError(try GraphCandidateValidator.validate(bad, against: source())) {
            XCTAssertEqual($0 as? GraphCandidateError, .invalidRelationship)
        }
    }

    func testEqualNamesDoNotMergeLocalMentionIDs() throws {
        let sentence = "Maya met another Maya."
        let mentions: [GraphCandidateRecord.Mention] = [
            .init(id: "person-1", kind: .person, surface: "Maya", excerpt: sentence),
            .init(id: "person-2", kind: .person, surface: "Maya", excerpt: sentence)
        ]
        let candidates = GraphCandidateRecord(version: 1, sourceID: "journal:synthetic", sourceRevision: 1, sourceDigest: digest,
                                              mentions: mentions, relationships: [])
        try GraphCandidateValidator.validate(candidates, against: .init(sourceID: candidates.sourceID,
                                                                        revision: 1, sourceDigest: digest, userPassages: [sentence]))
        XCTAssertNotEqual(candidates.mentions[0].id, candidates.mentions[1].id)
    }

    func testEqualTimestampDifferentDigestsHaveSeparateRecordsAndTombstones() {
        let key = SymmetricKey(size: .bits256)
        let sourceKey = GraphCandidateRepository.sourceKey("journal:one", uid: "synthetic", key: key)
        let first = String(repeating: "a", count: 64), second = String(repeating: "b", count: 64)
        XCTAssertNotEqual(
            GraphCandidateRepository.recordKey(sourceKey, revision: 100, sourceDigest: first, uid: "synthetic", key: key),
            GraphCandidateRepository.recordKey(sourceKey, revision: 100, sourceDigest: second, uid: "synthetic", key: key))
        XCTAssertNotEqual(
            GraphCandidateRepository.tombstoneKey(sourceKey, sourceDigest: first, uid: "synthetic", key: key),
            GraphCandidateRepository.tombstoneKey(sourceKey, sourceDigest: second, uid: "synthetic", key: key))
    }

    func testEncryptedRecordIsBoundToItsAccountAndDocumentContext() throws {
        let cipher = FieldCipher(key: SymmetricKey(size: .bits256))
        let encoded = try JSONEncoder().encode(record())
        let sealed = try cipher.encrypt(String(decoding: encoded, as: UTF8.self), context: "graphCandidates.record.v1|owner|doc")
        XCTAssertFalse(String(decoding: sealed.ciphertext, as: UTF8.self).contains("Maya"))
        XCTAssertThrowsError(try cipher.decrypt(sealed, context: "graphCandidates.record.v1|other|doc"))
        XCTAssertThrowsError(try cipher.decrypt(sealed, context: "graphCandidates.record.v1|owner|other"))
        let opened = try cipher.decrypt(sealed, context: "graphCandidates.record.v1|owner|doc")
        XCTAssertEqual(try JSONDecoder().decode(GraphCandidateRecord.self, from: Data(opened.utf8)), record())
    }

    func testRelationshipCannotDecodeAsAnOwnerDecision() throws {
        let data = try JSONEncoder().encode(record())
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var relations = try XCTUnwrap(json["relationships"] as? [[String: Any]])
        relations[0]["status"] = "accepted"
        json["relationships"] = relations
        let forged = try JSONSerialization.data(withJSONObject: json)
        XCTAssertThrowsError(try JSONDecoder().decode(GraphCandidateRecord.self, from: forged))
    }

    func testWhitespaceMentionFailsClosed() {
        let candidate = GraphCandidateRecord(version: 1, sourceID: "journal:one", sourceRevision: 1, sourceDigest: digest,
            mentions: [.init(id: "m1", kind: .person, surface: " ", excerpt: "Maya is here")], relationships: [])
        XCTAssertThrowsError(try GraphCandidateValidator.validate(candidate,
            against: .init(sourceID: "journal:one", revision: 1, sourceDigest: digest, userPassages: ["Maya is here"]))) {
            XCTAssertEqual($0 as? GraphCandidateError, .invalidMention)
        }
    }

    @MainActor
    func testUnexpectedTransactionResultIsNotTreatedAsMissing() throws {
        XCTAssertNil(try GraphCandidateRepository.candidateData(from: NSNull()))
        XCTAssertThrowsError(try GraphCandidateRepository.candidateData(from: nil)) {
            XCTAssertEqual($0 as? GraphCandidateError, .malformedRecord)
        }
        XCTAssertThrowsError(try GraphCandidateRepository.candidateData(from: 42)) {
            XCTAssertEqual($0 as? GraphCandidateError, .malformedRecord)
        }
    }
}
