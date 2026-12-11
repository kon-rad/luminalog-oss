import CryptoKit
import Foundation
import XCTest
@testable import LuminaLog

final class GraphCandidatesTests: XCTestCase {
    private let text = "Maya and Ada are working on the garden."
    private let digest = String(repeating: "a", count: 64)

    private func source(_ passages: [String]? = nil) -> GraphCandidateSource {
        GraphCandidateSource(sourceID: "chat:synthetic", revision: 123, sourceDigest: digest,
                             userPassages: passages ?? [text], sourceGeneration: 1)
    }

    private func record() -> GraphCandidateRecord {
        GraphCandidateRecord(version: 1, sourceID: "chat:synthetic", sourceRevision: 123, sourceDigest: digest,
            mentions: [
                .init(id: "m1", kind: .person, surface: "Maya", excerpt: text),
                .init(id: "m2", kind: .person, surface: "Ada", excerpt: text)
            ], relationships: [.init(subjectID: "m1", predicate: "works with", objectID: "m2", excerpt: text)], sourceGeneration: 1)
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
        let different = GraphCandidateSource(sourceID: "chat:synthetic", revision: 124, sourceDigest: digest, userPassages: [text], sourceGeneration: 1)
        XCTAssertThrowsError(try GraphCandidateValidator.validate(record(), against: different)) {
            XCTAssertEqual($0 as? GraphCandidateError, .invalidSource)
        }
        let editedSameTimestamp = GraphCandidateSource(sourceID: "chat:synthetic", revision: 123,
            sourceDigest: String(repeating: "b", count: 64), userPassages: [text], sourceGeneration: 1)
        XCTAssertThrowsError(try GraphCandidateValidator.validate(record(), against: editedSameTimestamp)) {
            XCTAssertEqual($0 as? GraphCandidateError, .invalidSource)
        }
        var bad = record()
        bad = GraphCandidateRecord(version: bad.version, sourceID: bad.sourceID, sourceRevision: bad.sourceRevision, sourceDigest: bad.sourceDigest,
            mentions: bad.mentions, relationships: [.init(subjectID: "m1", predicate: "works with", objectID: "invented", excerpt: text)], sourceGeneration: 1)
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
                                              mentions: mentions, relationships: [], sourceGeneration: 1)
        try GraphCandidateValidator.validate(candidates, against: .init(sourceID: candidates.sourceID,
                                                                        revision: 1, sourceDigest: digest, userPassages: [sentence], sourceGeneration: 1))
        XCTAssertNotEqual(candidates.mentions[0].id, candidates.mentions[1].id)
    }

    func testEqualTimestampDifferentDigestsHaveSeparateRecordsAndTombstones() {
        let key = SymmetricKey(size: .bits256)
        let sourceKey = GraphCandidateRepository.sourceKey("journal:one", uid: "synthetic", key: key)
        let first = String(repeating: "a", count: 64), second = String(repeating: "b", count: 64)
        XCTAssertNotEqual(
            GraphCandidateRepository.recordKey(sourceKey, revision: 100, sourceDigest: first, sourceGeneration: 1, uid: "synthetic", key: key),
            GraphCandidateRepository.recordKey(sourceKey, revision: 100, sourceDigest: second, sourceGeneration: 1, uid: "synthetic", key: key))
        XCTAssertNotEqual(
            GraphCandidateRepository.tombstoneKey(sourceKey, sourceDigest: first, sourceGeneration: 1, uid: "synthetic", key: key),
            GraphCandidateRepository.tombstoneKey(sourceKey, sourceDigest: second, sourceGeneration: 1, uid: "synthetic", key: key))
    }

    func testGenerationBindsCandidateAndKeysAcrossSameTextEdits() {
        let newer = GraphCandidateSource(sourceID: "chat:synthetic", revision: 123, sourceDigest: digest,
                                         userPassages: [text], sourceGeneration: 3)
        XCTAssertThrowsError(try GraphCandidateValidator.validate(record(), against: newer))
        var legacy = record(); legacy.sourceGeneration = nil
        XCTAssertThrowsError(try GraphCandidateValidator.validate(legacy, against: source()))
        let key = SymmetricKey(size: .bits256)
        let sourceKey = GraphCandidateRepository.sourceKey("chat:synthetic", uid: "owner", key: key)
        XCTAssertNotEqual(GraphCandidateRepository.recordKey(sourceKey, revision: 1, sourceDigest: digest, sourceGeneration: 1, uid: "owner", key: key),
                          GraphCandidateRepository.recordKey(sourceKey, revision: 1, sourceDigest: digest, sourceGeneration: 3, uid: "owner", key: key))
        XCTAssertNotEqual(GraphCandidateRepository.tombstoneKey(sourceKey, sourceDigest: digest, sourceGeneration: 1, uid: "owner", key: key),
                          GraphCandidateRepository.tombstoneKey(sourceKey, sourceDigest: digest, sourceGeneration: 3, uid: "owner", key: key))
    }

    func testMixedLegacyAndCurrentCandidatesSkipOnlyAuthenticatedLegacy() throws {
        let key = SymmetricKey(size: .bits256), uid = "owner"
        var legacy = record(); legacy.sourceGeneration = nil
        let sourceKey = GraphCandidateRepository.sourceKey(legacy.sourceID, uid: uid, key: key)
        let legacyID = GraphCandidateRepository.legacyRecordKey(sourceKey, revision: legacy.sourceRevision,
                                                               sourceDigest: legacy.sourceDigest, uid: uid, key: key)
        let current = record()
        let currentID = GraphCandidateRepository.recordKey(sourceKey, revision: current.sourceRevision,
            sourceDigest: current.sourceDigest, sourceGeneration: 1, uid: uid, key: key)
        let locators = try [(legacyID, legacy), (currentID, current)].compactMap { documentID, value in
            try GraphCandidateRepository.indexLocator(value, documentID: documentID, storedSourceKey: sourceKey, uid: uid, key: key)
        }
        XCTAssertEqual(locators.count, 1)
        XCTAssertEqual(locators.first?.sourceGeneration, 1)
        XCTAssertThrowsError(try GraphCandidateRepository.indexLocator(legacy, documentID: currentID, storedSourceKey: sourceKey, uid: uid, key: key))
        XCTAssertThrowsError(try GraphCandidateRepository.indexLocator(legacy, documentID: legacyID, storedSourceKey: "wrong", uid: uid, key: key))
        var malformed = legacy
        malformed = GraphCandidateRecord(version: 1, sourceID: legacy.sourceID, sourceRevision: legacy.sourceRevision,
            sourceDigest: legacy.sourceDigest, mentions: [], relationships: legacy.relationships)
        XCTAssertThrowsError(try GraphCandidateRepository.indexLocator(malformed, documentID: legacyID, storedSourceKey: sourceKey, uid: uid, key: key))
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
            mentions: [.init(id: "m1", kind: .person, surface: " ", excerpt: "Maya is here")], relationships: [], sourceGeneration: 1)
        XCTAssertThrowsError(try GraphCandidateValidator.validate(candidate,
            against: .init(sourceID: "journal:one", revision: 1, sourceDigest: digest, userPassages: ["Maya is here"], sourceGeneration: 1))) {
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
