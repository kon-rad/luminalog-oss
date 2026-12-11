import Foundation

/// What a fact is about. Raw values are the Firestore and wire names, shared with
/// `USER_FACT_CATEGORIES` in `server/src/services/userFacts.ts`. `allCases` order is
/// the section order on screen.
enum UserFactCategory: String, Codable, CaseIterable, Sendable {
    case person, place, work, interest, goal, identity, event

    /// Decodes both canonical v2 categories and legacy v1 raw strings so
    /// already-encrypted Firestore documents never fail to open.
    static func decodeMigrating(_ raw: String) -> UserFactCategory? {
        if let current = UserFactCategory(rawValue: raw) { return current }
        switch raw {
        case "struggle", "lifeEvent": return .event
        case "commitment":            return .goal
        case "preference":            return .interest
        case "value":                 return .identity
        default:                      return nil
        }
    }

    /// Section title in "Memory".
    var label: String {
        switch self {
        case .person: return "People"
        case .place: return "Places"
        case .work: return "Work and projects"
        case .interest: return "Interests and routines"
        case .goal: return "Goals and plans"
        case .identity: return "Values and identity"
        case .event: return "Moments and events"
        }
    }

    /// Singular, for the editor's picker and the voice memory block.
    var singular: String {
        switch self {
        case .person: return "Person"
        case .place: return "Place"
        case .work: return "Work or project"
        case .interest: return "Interest or routine"
        case .goal: return "Goal or plan"
        case .identity: return "Value or identity"
        case .event: return "Moment or event"
        }
    }

    var systemImage: String {
        switch self {
        case .person: return "person.2"
        case .place: return "mappin.and.ellipse"
        case .work: return "briefcase"
        case .interest: return "sparkles"
        case .goal: return "flag"
        case .identity: return "heart"
        case .event: return "star"
        }
    }
}

/// Which source produced an evidence reference.
enum MemorySourceKind: String, Codable, Hashable, Sendable {
    case journal
    case voiceCall
    case textChat
    case lifeStory

    var label: String {
        switch self {
        case .journal: return "Journal"
        case .voiceCall: return "Voice call"
        case .textChat: return "Text chat"
        case .lifeStory: return "Life story"
        }
    }

    var systemImage: String {
        switch self {
        case .journal: return "book.closed"
        case .voiceCall: return "phone.fill"
        case .textChat: return "bubble.left.and.bubble.right"
        case .lifeStory: return "person.wave.2"
        }
    }
}

/// Typed reference stored in `UserFact.evidence`. Bare v1 `<entryId>` strings
/// decode as `.journal` for full backward compatibility.
struct EvidenceRef: Hashable, Codable, Sendable {
    let kind: MemorySourceKind
    let id: String

    var encoded: String {
        switch kind {
        case .journal:   return "journal:\(id)"
        case .voiceCall: return "call:\(id)"
        case .textChat:  return "chat:\(id)"
        case .lifeStory: return "lifeStory:\(id)"
        }
    }

    init(kind: MemorySourceKind, id: String) {
        self.kind = kind
        self.id = id
    }

    init(encoded: String) {
        if encoded.hasPrefix("journal:") {
            self.kind = .journal
            self.id = String(encoded.dropFirst("journal:".count))
        } else if encoded.hasPrefix("call:") {
            self.kind = .voiceCall
            self.id = String(encoded.dropFirst("call:".count))
        } else if encoded.hasPrefix("chat:") {
            self.kind = .textChat
            self.id = String(encoded.dropFirst("chat:".count))
        } else if encoded.hasPrefix("lifeStory:") {
            self.kind = .lifeStory
            self.id = String(encoded.dropFirst("lifeStory:".count))
        } else {
            // Backward compatibility: v1 facts stored bare journal entry IDs.
            self.kind = .journal
            self.id = encoded
        }
    }
}

enum UserFactMemoryKind: String, Codable, CaseIterable, Sendable {
    case semantic
    case episodic

    var label: String {
        switch self {
        case .semantic: return "Durable fact"
        case .episodic: return "Key memory"
        }
    }
}

/// Explicit link from a `UserFact` to a beat inside a journal entry's CognitiveMap.
struct FactBeatLink: Codable, Hashable, Sendable {
    var entryId: String
    var beatId: String
    var beatText: String
}

/// Sealed v2 metadata blob stored under AAD `userFacts.meta`.
struct UserFactMeta: Codable, Equatable, Sendable {
    var v: Int = 1
    var memoryKind: UserFactMemoryKind = .semantic
    var importance: Int = 5
    var beatLinks: [FactBeatLink] = []
}

enum UserFactStatus: String, Codable, Sendable {
    /// True now, as far as Argo knows.
    case active
    /// Was true, then stopped (`validTo` is set). Kept, never deleted: the change is the story.
    case invalidated
    /// The user deleted it. A tombstone, kept so extraction never proposes it again.
    case rejected
}

enum UserFactOrigin: String, Codable, Sendable {
    case extracted
    case user
}

/// A change extraction wanted to make to a fact the user owns. Shown as "Argo
/// noticed"; applied only if the user accepts. Stored sealed (AAD `userFacts.proposal`).
struct UserFactProposal: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case update, invalidate }
    var kind: Kind
    var statement: String?
    var validTo: Date?
    var reason: String?
    var evidence: [String]
}

/// One stored fact, decrypted. Firestore doc `userFacts/{uid}/facts/{id}`; `category`,
/// `subject`, `statement`, `proposal`, and `meta` are sealed, the rest is plaintext metadata.
/// Mapping lives in `FirestoreMapping.swift`.
/// Spec: docs/superpowers/specs/2026-12-02-memory-facts-v2-crosslink-design.md.
struct UserFact: Identifiable, Equatable, Sendable {
    let id: String
    var category: UserFactCategory
    /// The person, place or thing, 1 to 5 words. May be empty for a fact the user added.
    var subject: String
    /// One second-person sentence ("Maya is your younger sister.").
    var statement: String
    var status: UserFactStatus
    var origin: UserFactOrigin
    /// True once the user created, edited, ended, restored, deleted or accepted a change
    /// to it. Extraction may then only add evidence or leave a proposal.
    var userAuthored: Bool
    /// Typed source refs (`journal:...`, `call:...`, `chat:...`, `lifeStory:...`, or legacy bare entry ids).
    var evidence: [String]
    /// Earliest and latest cited episode (creation time for a fact the user added).
    var firstObservedAt: Date
    var lastConfirmedAt: Date
    /// When it was true in the user's life. nil `validFrom` = unknown; nil `validTo` = still true.
    var validFrom: Date?
    var validTo: Date?
    /// The fact that replaced this one, when both came from the same batch.
    var supersededBy: String?
    var proposal: UserFactProposal?
    var createdAt: Date
    var updatedAt: Date
    var model: String
    var promptVersion: Int
    var memoryKind: UserFactMemoryKind = .semantic
    var importance: Int = 5
    var beatLinks: [FactBeatLink] = []

    var evidenceRefs: [EvidenceRef] {
        evidence.map(EvidenceRef.init(encoded:))
    }

    /// Deterministic local salience score (`0.0...1.0`) combining extraction importance,
    /// reinforcement, cross-source diversity, concept-map linkage, user authorship,
    /// and gentle decay for low-importance episodic memories.
    func effectiveImportance(now: Date = Date()) -> Double {
        let base = Double(max(1, min(10, importance)) - 1) / 9.0
        let refs = evidenceRefs
        let reinforce = min(log2(1.0 + Double(refs.count)) / 3.0, 1.0)
        let distinctKinds = Set(refs.map(\.kind)).count
        let crossSource = min(Double(max(0, distinctKinds - 1)) / 2.0, 1.0)
        let mapLinkBoost = beatLinks.isEmpty ? 0.0 : 1.0
        let userBoost = userAuthored ? 1.0 : 0.0

        let days = max(0.0, now.timeIntervalSince(lastConfirmedAt) / 86_400.0)
        let decay = (memoryKind == .episodic && importance <= 5) ? exp(-days / 120.0) : 1.0

        return decay * (
            0.44 * base
          + 0.18 * reinforce
          + 0.12 * crossSource
          + 0.10 * mapLinkBoost
          + 0.16 * userBoost
        )
    }

    /// True if this fact cites the given journal entry id (whether bare or `journal:`-prefixed).
    func citesJournal(entryId: String) -> Bool {
        evidenceRefs.contains { $0.kind == .journal && $0.id == entryId }
    }
}

/// Plaintext bookkeeping at `userFacts/{uid}/state/extraction`.
struct UserFactExtractionState: Equatable, Sendable {
    /// Episode id to the stamp (ms) it was read at.
    var processed: [String: Int64] = [:]
    /// Failed batches that included the episode. Solo at 2, skipped at 4.
    var failures: [String: Int] = [:]
    /// Episode id to the stamp it was given up at. Retried once it changes.
    var skipped: [String: Int64] = [:]
    /// "Learn from my journal".
    var learning: Bool = true
    var promptVersion: Int = 0
}

// MARK: - Wire contract (POST /v1/ai/user-facts)

struct EpisodeBeatHintInput: Encodable, Equatable, Sendable {
    let id: String
    let text: String
    let kind: String
}

/// One episode in the request. PLAINTEXT, built on device; the server forgets it.
struct UserFactsEntryInput: Encodable, Equatable, Sendable {
    let id: String
    let sourceKind: String?
    /// Local `yyyy-MM-dd`, a hint for the model. Stored dates come from episode `date`.
    let date: String
    let title: String
    let text: String
    let beats: [EpisodeBeatHintInput]?
    let sourceRevision: Int64?
    let sourceDigest: String?

    init(
        id: String,
        sourceKind: String? = nil,
        date: String,
        title: String,
        text: String,
        beats: [EpisodeBeatHintInput]? = nil,
        sourceRevision: Int64? = nil, sourceDigest: String? = nil
    ) {
        self.id = id
        self.sourceKind = sourceKind
        self.date = date
        self.title = title
        self.text = text
        self.beats = beats
        self.sourceRevision = sourceRevision
        self.sourceDigest = sourceDigest
    }
}

struct KnownFactInput: Encodable, Equatable, Sendable {
    /// Short ref (`f1`...) the ops point back at. Mapped to a fact id on device.
    let ref: String
    let category: String
    let subject: String
    let statement: String
    let since: String?
    let userAuthored: Bool
}

struct RejectedFactInput: Encodable, Equatable, Sendable {
    let category: String
    let statement: String
}

struct UserFactsRequest: Encodable, Equatable, Sendable {
    let entries: [UserFactsEntryInput]
    let facts: [KnownFactInput]
    let rejected: [RejectedFactInput]
    var includeGraphCandidates: Bool? = nil
    var personaId: String? = nil
}

/// One op from the server. `op` and `category` are Strings, not enums, so a newer
/// server adding a kind can't break decoding for this build: the merger ignores
/// what it does not know.
struct UserFactOperation: Decodable, Equatable, Sendable {
    let op: String
    var ref: String? = nil
    var category: String? = nil
    var memoryKind: String? = nil
    var importance: Int? = nil
    var subject: String? = nil
    var statement: String? = nil
    var reason: String? = nil
    let evidence: [String]
    var beatIds: [String]? = nil
}

struct UserFactsResponse: Decodable, Equatable, Sendable {
    let ops: [UserFactOperation]
    let model: String
    var graphCandidates: [GraphCandidateRecord]? = nil
}

/// The one AI call the reconciler needs. Narrow so tests stub one method.
/// `ProxyAIService` conforms.
protocol UserFactExtracting: AnyObject {
    func extractUserFacts(_ request: UserFactsRequest) async throws -> UserFactsResponse
}
