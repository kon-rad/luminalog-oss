import CryptoKit
import FirebaseFirestore
import Foundation
import XCTest
@testable import LuminaLog

final class GraphEvidenceReaderTests: XCTestCase {
    func testCanonicalDigestIsStableAndBindsSourceAndPassageIdentity() throws {
        let source = try GraphEvidenceSource.make(sourceID: "journal:one", passages: [.init(id: "body", text: "Example text")])
        XCTAssertEqual(source.digest, "85779de231aa465aa8ea4dd461f5a7707aa4321e5d7459337624d1372735714f")
        XCTAssertTrue(source.containsUserExcerpt("Example"))
        XCTAssertFalse(source.containsUserExcerpt("Not present"))
        XCTAssertNotEqual(source.digest, try GraphEvidenceSource.make(sourceID: "journal:two", passages: [.init(id: "body", text: "Example text")]).digest)
        XCTAssertNotEqual(source.digest, try GraphEvidenceSource.make(sourceID: "journal:one", passages: [.init(id: "other", text: "Example text")]).digest)
        XCTAssertEqual(try GraphEvidenceSource.matching(source, source, sourceID: "journal:one"), source)
        let changed = try GraphEvidenceSource.make(sourceID: "journal:one", passages: [.init(id: "body", text: "Changed text")])
        XCTAssertThrowsError(try GraphEvidenceSource.matching(source, changed, sourceID: "journal:one"))
        XCTAssertThrowsError(try GraphEvidenceSource.matching(source, source, sourceID: "journal:other"))
        XCTAssertThrowsError(try GraphEvidenceSource.make(sourceID: "journal:one", passages: [.init(id: "body", text: "a"), .init(id: "body", text: "b")]))
        XCTAssertThrowsError(try GraphEvidenceReference("journal:../other"))
        XCTAssertThrowsError(try GraphEvidenceReference("unknown:one"))
    }

    func testRecordedPassageDigestBindsStoredDateAndPassage() throws {
        let original = try GraphEvidenceSource.make(sourceID: "chat:one", passages: [
            .init(id: "a", text: "same excerpt", recordedAt: Date(timeIntervalSince1970: 100), recordedTimestamp: .init(seconds: 100, nanoseconds: 0)),
            .init(id: "b", text: "same excerpt", recordedAt: Date(timeIntervalSince1970: 200), recordedTimestamp: .init(seconds: 200, nanoseconds: 0))])
        let changed = try GraphEvidenceSource.make(sourceID: "chat:one", passages: [
            .init(id: "a", text: "same excerpt", recordedAt: Date(timeIntervalSince1970: 101), recordedTimestamp: .init(seconds: 101, nanoseconds: 0)),
            .init(id: "b", text: "same excerpt", recordedAt: Date(timeIntervalSince1970: 200), recordedTimestamp: .init(seconds: 200, nanoseconds: 0))])
        XCTAssertEqual(original.digest, changed.digest)
        XCTAssertNotEqual(try original.recordedPassageDigest(id: "a"), try changed.recordedPassageDigest(id: "a"))
        XCTAssertNotEqual(try original.recordedPassageDigest(id: "a"), try original.recordedPassageDigest(id: "b"))
        XCTAssertThrowsError(try GraphEvidenceSource.matching(original, changed, sourceID: "chat:one"))
        let oldEvidence = Data("{\"sourceID\":\"chat:one\",\"sourceDigest\":\"x\",\"assertionID\":\"f\",\"excerpt\":\"same\"}".utf8)
        let decoded = try JSONDecoder().decode(GraphOwnerEvidence.self, from: oldEvidence)
        XCTAssertNil(try decoded.recordedDate(in: original))
    }

    func testOneNanosecondSourceDateChangeChangesProofAndRejectsOldCitation() throws {
        let cipher = FieldCipher(key: SymmetricKey(size: .bits256))
        let content = try cipher.sealed("Same source text", "journals.content")
        let incarnation = UUID().uuidString.lowercased()
        let first: [String: Any] = ["userId": "alice", "type": "text", "content": content,
            "graphSourceIncarnation": incarnation, "graphSourceGeneration": Int64(1),
            "createdAt": Timestamp(seconds: 1_700_000_000, nanoseconds: 0)]
        var second = first
        second["createdAt"] = Timestamp(seconds: 1_700_000_000, nanoseconds: 1)
        let a = try GraphEvidenceDecoding.journal(sourceID: "journal:one", documentID: "one", data: first, ownerID: "alice", cipher: cipher)
        let b = try GraphEvidenceDecoding.journal(sourceID: "journal:one", documentID: "one", data: second, ownerID: "alice", cipher: cipher)
        XCTAssertEqual(a.passages[0].recordedAt, b.passages[0].recordedAt)
        XCTAssertEqual(a.digest, b.digest)
        let proof = try XCTUnwrap(a.recordedPassageDigest(id: "body"))
        XCTAssertNotEqual(proof, try b.recordedPassageDigest(id: "body"))
        XCTAssertThrowsError(try GraphEvidenceSource.matching(a, b, sourceID: "journal:one"))
        let citation = GraphOwnerEvidence(sourceID: "journal:one", sourceDigest: a.digest, assertionID: "fact",
            excerpt: "Same", sourceGeneration: 1, recordedPassageID: "body", recordedPassageDigest: proof)
        XCTAssertThrowsError(try citation.recordedDate(in: b))
    }

    func testGenerationRequiresSafeIntegerAndRejectsChangesAcrossSourceReads() throws {
        let incarnation = UUID().uuidString.lowercased()
        let otherIncarnation = UUID().uuidString.lowercased()
        let good: [String: Any] = ["graphSourceIncarnation": incarnation, "graphSourceGeneration": Int64(3)]
        XCTAssertEqual(try GraphEvidenceGeneration.required(good), 3)
        XCTAssertEqual(try GraphEvidenceGeneration.requiredIncarnation(good), incarnation)
        XCTAssertEqual(try GraphEvidenceGeneration.requireSame(good, good), 3)
        for invalid: Any in [true, 0, -1, 1.5, "3", Int64(9_007_199_254_740_992)] {
            XCTAssertThrowsError(try GraphEvidenceGeneration.required(["graphSourceGeneration": invalid]))
        }
        XCTAssertThrowsError(try GraphEvidenceGeneration.required([:]))
        for invalidIncarnation: Any in ["", "not-a-uuid", UUID().uuidString.uppercased(), 42, true] {
            XCTAssertThrowsError(try GraphEvidenceGeneration.requiredIncarnation(["graphSourceIncarnation": invalidIncarnation]))
        }
        XCTAssertThrowsError(try GraphEvidenceGeneration.requiredIncarnation([:]))
        XCTAssertThrowsError(try GraphEvidenceGeneration.requireSame(good, ["graphSourceIncarnation": incarnation, "graphSourceGeneration": Int64(4)]))
        XCTAssertThrowsError(try GraphEvidenceGeneration.requireSame(good, ["graphSourceIncarnation": otherIncarnation, "graphSourceGeneration": Int64(3)])) {
            XCTAssertEqual($0 as? GraphEvidenceError, .sourceChanged)
        }
        let activeRegistry = GraphSourceRegistry.createFields(incarnation: incarnation, generation: 3)
        XCTAssertNoThrow(try GraphEvidenceGeneration.validateRegistry(activeRegistry, expectedIncarnation: incarnation, expectedGeneration: 3))
        XCTAssertThrowsError(try GraphEvidenceGeneration.validateRegistry(
            ["incarnation": incarnation, "generation": Int64(3), "deleted": true],
            expectedIncarnation: incarnation, expectedGeneration: 3)) {
            XCTAssertEqual($0 as? GraphEvidenceError, .sourceChanged)
        }
        XCTAssertThrowsError(try GraphEvidenceGeneration.validateRegistry(
            ["incarnation": otherIncarnation, "generation": Int64(3), "deleted": false],
            expectedIncarnation: incarnation, expectedGeneration: 3)) {
            XCTAssertEqual($0 as? GraphEvidenceError, .sourceChanged)
        }
        XCTAssertThrowsError(try GraphEvidenceGeneration.validateRegistry(
            ["incarnation": incarnation, "generation": Int64(4), "deleted": false],
            expectedIncarnation: incarnation, expectedGeneration: 3)) {
            XCTAssertEqual($0 as? GraphEvidenceError, .sourceChanged)
        }
        XCTAssertThrowsError(try GraphEvidenceGeneration.validateRegistry(
            ["incarnation": incarnation, "generation": Int64(3), "deleted": false, "extra": true],
            expectedIncarnation: incarnation, expectedGeneration: 3)) {
            XCTAssertEqual($0 as? GraphEvidenceError, .unavailable)
        }
        let first = try GraphEvidenceSource.make(sourceID: "journal:one", passages: [.init(id: "body", text: "same")], generation: 3)
        let changed = try GraphEvidenceSource.make(sourceID: "journal:one", passages: [.init(id: "body", text: "same")], generation: 4)
        XCTAssertEqual(first.digest, changed.digest)
        XCTAssertThrowsError(try GraphEvidenceSource.matching(first, changed, sourceID: "journal:one"))
    }

    func testJournalOwnerCipherAndSettledStatusAreRequired() throws {
        let cipher = FieldCipher(key: SymmetricKey(size: .bits256))
        let encrypted = try cipher.sealed("A private synthetic entry", "journals.content")
        let incarnation = UUID().uuidString.lowercased()
        var data: [String: Any] = ["userId": "alice", "type": "text", "content": encrypted,
                                   "graphSourceIncarnation": incarnation, "graphSourceGeneration": Int64(1)]
        let source = try GraphEvidenceDecoding.journal(sourceID: "journal:one", documentID: "one", data: data, ownerID: "alice", cipher: cipher)
        XCTAssertTrue(source.containsUserExcerpt("synthetic entry"))
        var withoutIncarnation = data
        withoutIncarnation.removeValue(forKey: "graphSourceIncarnation")
        XCTAssertThrowsError(try GraphEvidenceDecoding.journal(sourceID: "journal:one", documentID: "one", data: withoutIncarnation, ownerID: "alice", cipher: cipher))
        for unsafe in [["media": [["type": "image"]]],
                       ["media": "malformed"],
                       ["handwritingTranscription": ["modelId": "x"]],
                       ["transcriptStatus": "ready"]] as [[String: Any]] {
            var withUnsafeMetadata = data
            for (key, value) in unsafe { withUnsafeMetadata[key] = value }
            XCTAssertThrowsError(try GraphEvidenceDecoding.journal(sourceID: "journal:one", documentID: "one", data: withUnsafeMetadata, ownerID: "alice", cipher: cipher))
        }
        var emptyMedia = data
        emptyMedia["media"] = [] as [String]
        XCTAssertEqual(try GraphEvidenceDecoding.journal(sourceID: "journal:one", documentID: "one", data: emptyMedia, ownerID: "alice", cipher: cipher), source)
        for nonOwnerAttributedType in ["hand", "image", "voice", "video"] {
            var nonOwner = data
            nonOwner["type"] = nonOwnerAttributedType
            XCTAssertThrowsError(try GraphEvidenceDecoding.journal(sourceID: "journal:one", documentID: "one", data: nonOwner, ownerID: "alice", cipher: cipher))
        }
        XCTAssertThrowsError(try GraphEvidenceDecoding.journal(sourceID: "journal:one", documentID: "other", data: data, ownerID: "alice", cipher: cipher))
        XCTAssertThrowsError(try GraphEvidenceDecoding.journal(sourceID: "journal:one", documentID: "one", data: data, ownerID: "bob", cipher: cipher))
        data["processingStatus"] = "processing"
        XCTAssertThrowsError(try GraphEvidenceDecoding.journal(sourceID: "journal:one", documentID: "one", data: data, ownerID: "alice", cipher: cipher))
        data["processingStatus"] = "ready"
        let wrongCipher = FieldCipher(key: SymmetricKey(size: .bits256))
        XCTAssertThrowsError(try GraphEvidenceDecoding.journal(sourceID: "journal:one", documentID: "one", data: data, ownerID: "alice", cipher: wrongCipher))
    }

    func testChatUsesOnlyVerifiedUserTurnsInStableOrder() throws {
        let cipher = FieldCipher(key: SymmetricKey(size: .bits256))
        func message(_ role: String, _ text: String, _ at: TimeInterval) throws -> [String: Any] {
            ["role": role, "text": try cipher.sealed(text, "messages.text"), "createdAt": Timestamp(date: Date(timeIntervalSince1970: at))]
        }
        let messages: [(id: String, data: [String: Any])] = [
            ("b", try message("user", "Second thought", 2)),
            ("assistant", try message("assistant", "Assistant suggestion", 1.5)),
            ("a", try message("user", "First thought", 1))
        ]
        let sourceID = "chat:chat-1"
        let reference = try GraphEvidenceReference(sourceID)
        let incarnation = UUID().uuidString.lowercased()
        let data: [String: Any] = ["userId": "alice", "graphSourceIncarnation": incarnation, "graphSourceGeneration": Int64(1), "kind": "text", "lastMessageAt": Timestamp(date: Date(timeIntervalSince1970: 2))]
        let source = try GraphEvidenceDecoding.chat(sourceID: sourceID, reference: reference, data: data,
                                                    messages: messages, ownerID: "alice", cipher: cipher)
        XCTAssertEqual(source.passages.map(\.id), ["a", "b"])
        XCTAssertTrue(source.containsUserExcerpt("First thought"))
        XCTAssertFalse(source.containsUserExcerpt("Assistant suggestion"))
        var withoutIncarnation = data
        withoutIncarnation.removeValue(forKey: "graphSourceIncarnation")
        XCTAssertThrowsError(try GraphEvidenceDecoding.chat(sourceID: sourceID, reference: reference, data: withoutIncarnation,
                                                            messages: messages, ownerID: "alice", cipher: cipher))
        XCTAssertThrowsError(try GraphEvidenceDecoding.chat(sourceID: sourceID, reference: reference, data: data,
                                                            messages: messages, ownerID: "bob", cipher: cipher))
        XCTAssertThrowsError(try GraphEvidenceDecoding.chat(sourceID: "call:chat-1", reference: try GraphEvidenceReference("call:chat-1"), data: data,
                                                            messages: messages, ownerID: "alice", cipher: cipher))
        var malformed = messages
        malformed.append(("bad", ["role": "user", "createdAt": Timestamp(date: Date())]))
        XCTAssertThrowsError(try GraphEvidenceDecoding.chat(sourceID: sourceID, reference: reference, data: data,
                                                            messages: malformed, ownerID: "alice", cipher: cipher))
        XCTAssertThrowsError(try GraphEvidenceDecoding.chat(sourceID: "call:chat-1", reference: try GraphEvidenceReference("call:chat-1"), data: ["userId": "alice", "graphSourceIncarnation": incarnation, "graphSourceGeneration": Int64(1), "kind": "voice", "endedReason": "ended", "rawTranscript": "Unknown speaker"], messages: [], ownerID: "alice", cipher: cipher))
        XCTAssertThrowsError(try GraphEvidenceDecoding.chat(sourceID: "call:chat-1", reference: try GraphEvidenceReference("call:chat-1"), data: ["userId": "alice", "graphSourceIncarnation": incarnation, "graphSourceGeneration": Int64(1), "kind": "voice"], messages: messages, ownerID: "alice", cipher: cipher))
        XCTAssertThrowsError(try GraphEvidenceDecoding.chat(sourceID: "call:chat-1", reference: try GraphEvidenceReference("call:chat-1"), data: ["userId": "alice", "graphSourceIncarnation": incarnation, "graphSourceGeneration": Int64(1), "kind": "voice", "endedReason": "ended"], messages: messages, ownerID: "alice", cipher: cipher))
        let recentData: [String: Any] = ["userId": "alice", "graphSourceIncarnation": incarnation, "graphSourceGeneration": Int64(1), "kind": "text", "lastMessageAt": Timestamp(date: Date())]
        XCTAssertThrowsError(try GraphEvidenceDecoding.chat(sourceID: sourceID, reference: reference, data: recentData, messages: messages, ownerID: "alice", cipher: cipher))
        let staleParent: [String: Any] = ["userId": "alice", "graphSourceIncarnation": incarnation, "graphSourceGeneration": Int64(1), "kind": "text", "lastMessageAt": Timestamp(date: Date(timeIntervalSince1970: 1))]
        XCTAssertThrowsError(try GraphEvidenceDecoding.chat(sourceID: sourceID, reference: reference, data: staleParent, messages: messages, ownerID: "alice", cipher: cipher))
        let recentAssistant = messages + [(id: "later-assistant", data: try message("assistant", "recent", 2_900))]
        let falselyOldParent: [String: Any] = ["userId": "alice", "graphSourceIncarnation": incarnation, "graphSourceGeneration": Int64(1), "kind": "text", "lastMessageAt": Timestamp(date: Date(timeIntervalSince1970: 2))]
        XCTAssertThrowsError(try GraphEvidenceDecoding.chat(sourceID: sourceID, reference: reference, data: falselyOldParent, messages: recentAssistant, ownerID: "alice", cipher: cipher, now: Date(timeIntervalSince1970: 3_000)))
        var malformedInterview = data
        malformedInterview["interviewId"] = 42
        XCTAssertThrowsError(try GraphEvidenceDecoding.chat(sourceID: sourceID, reference: reference, data: malformedInterview, messages: messages, ownerID: "alice", cipher: cipher)) {
            XCTAssertEqual($0 as? GraphEvidenceError, .invalidEvidence)
        }
        let lifeStory: [String: Any] = ["userId": "alice", "graphSourceIncarnation": incarnation, "graphSourceGeneration": Int64(1), "kind": "voice", "interviewId": "interview-1", "endedReason": "completed"]
        XCTAssertThrowsError(try GraphEvidenceDecoding.chat(sourceID: "lifeStory:chat-1", reference: try GraphEvidenceReference("lifeStory:chat-1"), data: lifeStory, messages: messages, ownerID: "alice", cipher: cipher)) {
            XCTAssertEqual($0 as? GraphEvidenceError, .unavailable)
        }
    }
}

final class GraphRecordedDateOrderingExtremesTests: XCTestCase {
    private let referenceEpoch: Int64 = 978_307_200

    func testPositiveAndNegativeSubnormalBoundaries() throws {
        let positive = Date(timeIntervalSinceReferenceDate: Double.leastNonzeroMagnitude)
        XCTAssertTrue(try GraphRecordedDateOrdering.isBefore(.init(seconds: referenceEpoch, nanoseconds: 0), boundary: positive))
        XCTAssertFalse(try GraphRecordedDateOrdering.isBefore(.init(seconds: referenceEpoch, nanoseconds: 1), boundary: positive))
        let negative = Date(timeIntervalSinceReferenceDate: -Double.leastNonzeroMagnitude)
        XCTAssertTrue(try GraphRecordedDateOrdering.isBefore(.init(seconds: referenceEpoch - 1, nanoseconds: 999_999_999), boundary: negative))
        XCTAssertFalse(try GraphRecordedDateOrdering.isBefore(.init(seconds: referenceEpoch, nanoseconds: 0), boundary: negative))
    }

    func testFullWidthShiftTransitionOnBothSidesOfZero() throws {
        // 2^-12 is where the exact binary fraction takes the shift-64 path.
        let transition = 1.0 / 4096.0
        for magnitude in [transition.nextDown, transition, transition.nextUp] {
            let positive = Date(timeIntervalSinceReferenceDate: magnitude)
            XCTAssertTrue(try GraphRecordedDateOrdering.isBefore(.init(seconds: referenceEpoch, nanoseconds: 244_140), boundary: positive))
            XCTAssertFalse(try GraphRecordedDateOrdering.isBefore(.init(seconds: referenceEpoch, nanoseconds: 244_141), boundary: positive))
            let negative = Date(timeIntervalSinceReferenceDate: -magnitude)
            XCTAssertTrue(try GraphRecordedDateOrdering.isBefore(.init(seconds: referenceEpoch - 1, nanoseconds: 999_755_859), boundary: negative))
            XCTAssertFalse(try GraphRecordedDateOrdering.isBefore(.init(seconds: referenceEpoch - 1, nanoseconds: 999_755_860), boundary: negative))
        }
    }

    func testRejectsInvalidNanosecondsNonfiniteAndOverflowBoundaries() throws {
        let zero = Date(timeIntervalSinceReferenceDate: 0)
        for nanos: Int32 in [-1, 1_000_000_000] {
            XCTAssertThrowsError(try GraphRecordedDateOrdering.isBefore(.init(seconds: referenceEpoch, nanoseconds: nanos), boundary: zero)) {
                XCTAssertEqual($0 as? GraphEvidenceError, .invalidEvidence)
            }
        }
        let timestamp = GraphEvidenceTimestamp(seconds: referenceEpoch, nanoseconds: 0)
        for interval in [Double.nan, .infinity, -.infinity, Double.greatestFiniteMagnitude,
                         -Double.greatestFiniteMagnitude, Double(Int64.max) - 4096] {
            XCTAssertThrowsError(try GraphRecordedDateOrdering.isBefore(timestamp, boundary: Date(timeIntervalSinceReferenceDate: interval)))
        }
        // A representable extreme whose epoch addition does not overflow is valid.
        XCTAssertFalse(try GraphRecordedDateOrdering.isBefore(timestamp,
            boundary: Date(timeIntervalSinceReferenceDate: Double(Int64.min))))
    }
}
