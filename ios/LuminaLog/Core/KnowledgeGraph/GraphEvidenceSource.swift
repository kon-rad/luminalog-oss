import CryptoKit
import Foundation

struct GraphEvidencePassage: Equatable, Sendable {
    /// `body` for a journal; the message document ID for a conversation turn.
    let id: String
    let text: String
    /// Stored source date, not an independently verified creation time.
    var recordedAt: Date? = nil
}

/// Source text is returned only after a confirmed owner-scoped server read.
/// It is a point-in-time result, not an authorization to reuse it indefinitely.
struct GraphEvidenceSource: Equatable, Sendable {
    let sourceID: String
    let digest: String
    /// Nil only for locally constructed fixtures and untrusted inputs. Server
    /// graph reads require a positive monotonic source generation.
    let generation: Int64?
    let passages: [GraphEvidencePassage]

    /// Two independent authoritative reads must agree before their content is
    /// offered for an owner decision. The caller still revalidates on use.
    static func matching(_ first: GraphEvidenceSource, _ second: GraphEvidenceSource,
                         sourceID: String) throws -> GraphEvidenceSource {
        guard first.sourceID == sourceID, second.sourceID == sourceID,
              first.digest == second.digest, first.generation == second.generation,
              first.passages == second.passages else {
            throw GraphEvidenceError.sourceChanged
        }
        return second
    }

    /// A separate versioned fingerprint binds the exact passage and recorded
    /// date while preserving v1 source digests for existing decisions.
    func recordedPassageDigest(id: String) throws -> String? {
        guard let passage = passages.first(where: { $0.id == id }), let date = passage.recordedAt,
              date.timeIntervalSince1970.isFinite else { return nil }
        struct Payload: Encodable {
            let domain: String
            let sourceID: String
            let passageID: String
            let text: String
            let timestampBits: UInt64
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let payload = Payload(domain: "argo.graph.recorded-passage.v2", sourceID: sourceID,
                              passageID: passage.id, text: passage.text,
                              timestampBits: date.timeIntervalSince1970.bitPattern)
        return SHA256.hash(data: try encoder.encode(payload)).map { String(format: "%02x", $0) }.joined()
    }

    func containsUserExcerpt(_ excerpt: String) -> Bool {
        guard !excerpt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              excerpt.utf8.count <= 2_000 else { return false }
        return passages.contains { $0.text.contains(excerpt) }
    }

    static func make(sourceID: String, passages: [GraphEvidencePassage], generation: Int64? = nil) throws -> GraphEvidenceSource {
        _ = try GraphEvidenceReference(sourceID)
        guard !passages.isEmpty, passages.count <= 4_096,
              Set(passages.map(\.id)).count == passages.count,
              passages.allSatisfy({ !$0.id.isEmpty && !$0.text.isEmpty }) else {
            throw GraphEvidenceError.invalidEvidence
        }
        var byteCount = 0
        for passage in passages {
            let (next, overflow) = byteCount.addingReportingOverflow(passage.id.utf8.count + passage.text.utf8.count)
            guard !overflow, next <= 4 * 1_024 * 1_024 else { throw GraphEvidenceError.sourceTooLarge }
            byteCount = next
        }
        var bytes = Data("argo.graph.evidence.v1".utf8)
        func appendLength(_ value: Int) {
            var length = UInt64(value).bigEndian
            withUnsafeBytes(of: &length) { bytes.append(contentsOf: $0) }
        }
        func appendString(_ value: String) {
            let data = Data(value.utf8)
            appendLength(data.count)
            bytes.append(data)
        }
        appendString(sourceID)
        appendLength(passages.count)
        for passage in passages { appendString(passage.id); appendString(passage.text) }
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return GraphEvidenceSource(sourceID: sourceID, digest: digest, generation: generation, passages: passages)
    }
}

enum GraphEvidenceError: Error, Equatable {
    case invalidSource
    case unavailable
    case accountChanged
    case missingSource
    case sourceChanged
    case invalidEvidence
    case sourceTooLarge
}

struct GraphEvidenceReference {
    enum Kind: String { case journal, chat, call, lifeStory }
    let kind: Kind
    let documentID: String

    init(_ sourceID: String) throws {
        let pieces = sourceID.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard pieces.count == 2, let kind = Kind(rawValue: String(pieces[0])),
              !pieces[1].isEmpty, !pieces[1].contains("/"),
              sourceID.utf8.count <= 512 else { throw GraphEvidenceError.invalidSource }
        self.kind = kind
        self.documentID = String(pieces[1])
    }
}
