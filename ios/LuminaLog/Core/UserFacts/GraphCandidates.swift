import Foundation

/// A candidate is a model suggestion, never an owner-confirmed identity or
/// correction. IDs are local to this record and cannot merge graph entities.
struct GraphCandidateRecord: Codable, Equatable, Sendable {
    struct Mention: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable { case person, project, place, event, other }
        let id: String
        let kind: Kind
        let surface: String
        let excerpt: String
    }

    struct Relationship: Codable, Equatable, Sendable {
        /// This type cannot represent an accepted decision. User confirmation
        /// is persisted separately through owner-authored graph records.
        enum Status: String, Codable, Sendable { case suggested }
        let subjectID: String
        let predicate: String
        let objectID: String
        let excerpt: String
        let status: Status

        init(subjectID: String, predicate: String, objectID: String, excerpt: String,
             status: Status = .suggested) {
            self.subjectID = subjectID
            self.predicate = predicate
            self.objectID = objectID
            self.excerpt = excerpt
            self.status = status
        }
    }

    let version: Int
    let sourceID: String
    let sourceRevision: Int64
    /// Digest of the complete, currently verified source; revision is only a locator.
    let sourceDigest: String
    let mentions: [Mention]
    let relationships: [Relationship]
    /// Missing on pre-fence records, which remain decodable but unavailable.
    var sourceGeneration: Int64? = nil
}

/// Passages come from a currently readable source, not from the model. For a
/// conversation these must be taken from user-role messages, not by parsing
/// labels in model-visible transcript text. Unknown-speaker transcripts must
/// supply no passages. Journal passages can use the journal entry body.
struct GraphCandidateSource: Sendable {
    let sourceID: String
    let revision: Int64
    let sourceDigest: String
    let userPassages: [String]
    let sourceGeneration: Int64
}

enum GraphCandidateError: Error, Equatable {
    case invalidSource
    case invalidEvidence
    case invalidMention
    case invalidRelationship
    case unavailable
    case sourceDeleted
    case staleSession
    case malformedRecord
    case candidateConflict
}

enum GraphCandidateValidator {
    static func validate(_ record: GraphCandidateRecord, against source: GraphCandidateSource) throws {
        guard record.version == 1, record.sourceID == source.sourceID,
              record.sourceRevision == source.revision, source.revision >= 0,
              record.sourceDigest == source.sourceDigest, isDigest(source.sourceDigest),
              source.sourceGeneration > 0, source.sourceGeneration <= 9_007_199_254_740_991,
              record.sourceGeneration == source.sourceGeneration,
              isCanonicalSource(source.sourceID) else { throw GraphCandidateError.invalidSource }
        guard record.mentions.count <= 24, record.relationships.count <= 24,
              source.userPassages.count <= 256,
              source.userPassages.reduce(0, { $0 + $1.utf8.count }) <= 64_000 else {
            throw GraphCandidateError.invalidEvidence
        }
        var mentions: [String: GraphCandidateRecord.Mention] = [:]
        for mention in record.mentions {
            guard isLocalID(mention.id), mentions[mention.id] == nil,
                  !mention.surface.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, mention.surface.count <= 120,
                  mention.excerpt.contains(mention.surface),
                  grounded(mention.excerpt, in: source.userPassages) else {
                throw GraphCandidateError.invalidMention
            }
            mentions[mention.id] = mention
        }
        for relation in record.relationships {
            guard let subject = mentions[relation.subjectID], let object = mentions[relation.objectID],
                  relation.subjectID != relation.objectID,
                  !relation.predicate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  relation.predicate.count <= 80,
                  relation.excerpt.contains(subject.surface), relation.excerpt.contains(object.surface),
                  grounded(relation.excerpt, in: source.userPassages) else {
                throw GraphCandidateError.invalidRelationship
            }
        }
    }

    private static func grounded(_ excerpt: String, in passages: [String]) -> Bool {
        guard !excerpt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              excerpt.count <= 500 else { return false }
        return passages.contains { $0.contains(excerpt) }
    }

    static func isCanonicalSource(_ source: String) -> Bool {
        ["journal:", "call:", "chat:", "lifeStory:"].contains { prefix in
            source.hasPrefix(prefix) && source.count > prefix.count && source.utf8.count <= 200
                && source == source.trimmingCharacters(in: .whitespacesAndNewlines)
                && !source.contains("/")
                && source.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
        }
    }

    static func isDigest(_ digest: String) -> Bool {
        digest.utf8.count == 64 && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func isLocalID(_ id: String) -> Bool {
        guard !id.isEmpty, id.utf8.count <= 64 else { return false }
        return id.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 }
    }
}
