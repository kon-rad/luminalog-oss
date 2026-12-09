import FirebaseFirestore
import Foundation

struct GraphVerifiedAssertionEvidence {
    let assertion: UserFact
    let source: GraphEvidenceSource
}

/// Validates that the owner-visible, non-rejected assertion actually cites
/// this canonical source. A legacy bare journal ID is interpreted exactly as
/// UserFact's existing EvidenceRef migration does.
enum GraphAssertionEvidenceRules {
    static func validate(_ fact: UserFact, assertionID: String, sourceID: String) throws {
        _ = try GraphEvidenceReference(sourceID)
        guard fact.id == assertionID, fact.status != .rejected,
              fact.evidenceRefs.contains(where: { $0.encoded == sourceID }) else {
            throw GraphEvidenceError.invalidEvidence
        }
    }
}

/// Resolves both halves of an owner-selected citation against current,
/// server-confirmed account data. It never uses a candidate, absent fact,
/// rejected assertion, cached source or assistant turn as accepted evidence.
///
/// Results are point-in-time: source/fact event observers must synchronously
/// invalidate already displayed graph state, and callers must re-resolve at
/// the publication boundary. The two reads here do not form a cross-document
/// Firestore transaction or an auth-mutation commit fence.
@MainActor
final class GraphAssertionEvidenceResolver {
    private let auth: AuthService
    private let keys: UserKeyStore
    private let firestore: Firestore
    let accountID: String
    private let generation: UUID
    var keyGeneration: UUID { generation }
    private let sources: GraphEvidenceReader

    init(auth: AuthService, keys: UserKeyStore, accountID: String, firestore: Firestore = .firestore()) throws {
        guard auth.currentUserId == accountID, keys.ownerID == accountID, keys.currentCipher != nil else {
            throw GraphEvidenceError.unavailable
        }
        self.auth = auth
        self.keys = keys
        self.firestore = firestore
        self.accountID = accountID
        self.generation = keys.generation
        self.sources = try GraphEvidenceReader(auth: auth, keys: keys, accountID: accountID, firestore: firestore)
    }

    func resolve(_ evidence: GraphOwnerEvidence) async throws -> GraphVerifiedAssertionEvidence {
        let first = try await readAssertion(id: evidence.assertionID)
        try GraphAssertionEvidenceRules.validate(first, assertionID: evidence.assertionID, sourceID: evidence.sourceID)
        let source = try await sources.resolve(sourceID: evidence.sourceID, expectedDigest: evidence.sourceDigest,
                                               excerpt: evidence.excerpt)
        try evidence.validateSourceGeneration(source)
        try checkAccount()
        let second = try await readAssertion(id: evidence.assertionID)
        try checkAccount()
        guard first == second else { throw GraphEvidenceError.sourceChanged }
        try GraphAssertionEvidenceRules.validate(second, assertionID: evidence.assertionID, sourceID: evidence.sourceID)
        return GraphVerifiedAssertionEvidence(assertion: second, source: source)
    }

    private func checkAccount() throws {
        guard auth.currentUserId == accountID, keys.ownerID == accountID,
              keys.generation == generation, keys.currentCipher != nil else {
            throw GraphEvidenceError.accountChanged
        }
    }

    private func readAssertion(id: String) async throws -> UserFact {
        guard !id.isEmpty, !id.contains("/"), id.utf8.count <= 512 else {
            throw GraphEvidenceError.invalidEvidence
        }
        try checkAccount()
        let document = try await firestore.collection("userFacts").document(accountID)
            .collection("facts").document(id).getDocument(source: .server)
        try checkAccount()
        guard !document.metadata.isFromCache, !document.metadata.hasPendingWrites else {
            throw GraphEvidenceError.unavailable
        }
        guard let data = document.data() else { throw GraphEvidenceError.missingSource }
        guard let cipher = keys.currentCipher else { throw GraphEvidenceError.accountChanged }
        return try UserFactGraphDecoding.decode(data, id: document.documentID, cipher: cipher)
    }
}
