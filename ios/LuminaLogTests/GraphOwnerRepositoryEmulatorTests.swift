import CryptoKit
import FirebaseAuth
import FirebaseCore
import FirebaseFirestore
import Foundation
import XCTest
@testable import LuminaLog

/// Set ARGO_LOCAL_EMULATORS=1 only with the local Auth/Firestore emulators
/// running for demo-argo-local and this checkout's Firestore rules loaded.
@MainActor
final class GraphOwnerRepositoryEmulatorTests: XCTestCase {
    func testJournalAcceptanceRejectsEditedSourceTombstoneAndDeletedEndpoint() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ARGO_LOCAL_EMULATORS"] == "1",
                          "Requires the local Auth and Firestore emulators")
        let name = "GraphOwner-" + UUID().uuidString
        let options = FirebaseOptions(googleAppID: "1:1234567890:ios:1234567890abcdef", gcmSenderID: "1234567890")
        options.projectID = "demo-argo-local"
        options.apiKey = "test-only-emulator-api-key"
        FirebaseApp.configure(name: name, options: options)
        let app = try XCTUnwrap(FirebaseApp.app(name: name))
        let firebaseAuth = Auth.auth(app: app)
        firebaseAuth.useEmulator(withHost: "127.0.0.1", port: 19399)
        let db = Firestore.firestore(app: app)
        let settings = db.settings
        settings.host = "127.0.0.1:19380"
        settings.isSSLEnabled = false
        db.settings = settings
        let uid = try await firebaseAuth.signInAnonymously().user.uid
        let auth = GraphOwnerEmulatorIdentity(uid: uid)
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: GraphOwnerEmulatorSecrets())
        _ = try await keys.loadCipher(userId: uid)
        let cipher = try XCTUnwrap(keys.currentCipher)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let journalID = UUID().uuidString
        let sourceID = "journal:\(journalID)"
        let body = "Maya and Ada started the garden."
        let entry = JournalEntry(id: journalID, userId: uid, type: .text, title: "Garden", createdAt: now, content: body)
        let journalRef = db.collection("journals").document(journalID)
        let registryRef = GraphSourceRegistry.journalDocument(db: db, uid: uid, journalId: journalID)
        let incarnation = GraphSourceRegistry.newIncarnation()
        var journalData = try entry.firestoreData(cipher: cipher)
        journalData["graphSourceIncarnation"] = incarnation
        journalData["graphSourceGeneration"] = Int64(1)
        let createBatch = db.batch()
        createBatch.setData(journalData, forDocument: journalRef)
        createBatch.setData(GraphSourceRegistry.createFields(incarnation: incarnation), forDocument: registryRef)
        try await createBatch.commit()
        let fact = UserFact(id: UUID().uuidString, category: .event, subject: "Garden", statement: "You started a garden.",
            status: .active, origin: .extracted, userAuthored: false, evidence: [sourceID], firstObservedAt: now,
            lastConfirmedAt: now, validFrom: now, validTo: nil, supersededBy: nil, proposal: nil,
            createdAt: now, updatedAt: now, model: "fixture", promptVersion: 1)
        try await db.collection("userFacts").document(uid).collection("facts").document(fact.id)
            .setData(try fact.firestoreData(cipher: cipher))
        let digest = try GraphEvidenceSource.make(sourceID: sourceID, passages: [.init(id: "body", text: body)]).digest
        let candidates = GraphCandidateRecord(version: 1, sourceID: sourceID, sourceRevision: 1, sourceDigest: digest,
            mentions: [.init(id: "m1", kind: .person, surface: "Maya", excerpt: body),
                       .init(id: "m2", kind: .person, surface: "Ada", excerpt: body)],
            relationships: [.init(subjectID: "m1", predicate: "works with", objectID: "m2", excerpt: body)], sourceGeneration: 1)
        let candidateSource = GraphCandidateSource(sourceID: sourceID, revision: 1, sourceDigest: digest, userPassages: [body], sourceGeneration: 1)
        let candidateRepo = GraphCandidateRepository(auth: auth, keys: keys, db: db)
        try await candidateRepo.save(candidates, source: candidateSource) {}
        // A valid pre-generation candidate coexists with the new record but
        // is never selectable or silently assigned a current generation.
        var legacyCandidate = candidates
        legacyCandidate.sourceGeneration = nil
        let sourceKey = GraphCandidateRepository.sourceKey(sourceID, uid: uid, key: try XCTUnwrap(keys.currentDataKey))
        let legacyID = GraphCandidateRepository.legacyRecordKey(sourceKey, revision: 1, sourceDigest: digest,
                                                                 uid: uid, key: try XCTUnwrap(keys.currentDataKey))
        let legacyJSON = String(decoding: try JSONEncoder().encode(legacyCandidate), as: UTF8.self)
        let legacyPayload = try cipher.sealed(legacyJSON, GraphCandidateRepository.context(uid, legacyID, kind: "record"))
        try await db.collection("userFacts").document(uid).collection("graphCandidates").document(legacyID)
            .setData(["sourceKey": sourceKey, "payload": legacyPayload])
        let listingObservation = try candidateRepo.observe(onInvalidated: {})
        defer { listingObservation.close() }
        for _ in 0..<100 {
            if listingObservation.gate.currentEpoch() != nil { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let listing = try await candidateRepo.confirmedListing(observation: listingObservation)
        XCTAssertEqual(listing.locators.count, 1)
        XCTAssertTrue(listing.locators.contains { $0.sourceID == sourceID && $0.sourceDigest == digest && $0.revision == 1 && $0.sourceGeneration == 1 })
        var appliedListing = false
        try candidateRepo.publish(listing, observation: listingObservation) { _ in appliedListing = true }
        XCTAssertTrue(appliedListing)
        try await candidateRepo.save(candidates, source: candidateSource) {} // exact retry
        let changedCandidates = GraphCandidateRecord(version: 1, sourceID: sourceID, sourceRevision: 1, sourceDigest: digest,
            mentions: [.init(id: "m1", kind: .person, surface: "Ada", excerpt: body),
                       .init(id: "m2", kind: .person, surface: "Maya", excerpt: body)],
            relationships: candidates.relationships, sourceGeneration: 1)
        do {
            try await candidateRepo.save(changedCandidates, source: candidateSource) {}
            XCTFail("An extraction overwrote the original candidate")
        } catch { }
        let owner = GraphOwnerRepository(auth: auth, keys: keys, db: db)
        let maya = GraphOwnerIdentity(id: UUID(), kind: .person, name: "Maya", aliases: [])
        let ada = GraphOwnerIdentity(id: UUID(), kind: .person, name: "Ada", aliases: [])
        _ = try await owner.saveIdentity(ada, expectedRevision: nil)
        let mention1 = GraphJournalMentionSelection(sourceID: sourceID, sourceDigest: digest, sourceGeneration: 1, candidateRevision: 1,
            mentionID: "m1", ownerIdentityID: maya.id, ownerIdentityRevision: 1)
        let mention2 = GraphJournalMentionSelection(sourceID: sourceID, sourceDigest: digest, sourceGeneration: 1, candidateRevision: 1,
            mentionID: "m2", ownerIdentityID: ada.id, ownerIdentityRevision: 1)
        try await owner.createIdentityAndAcceptJournalMention(maya, selection: mention1)
        try await owner.createIdentityAndAcceptJournalMention(maya, selection: mention1) // idempotent retry
        try await owner.acceptJournalMention(mention1) // same durable mapping
        do {
            try await owner.acceptJournalMention(.init(sourceID: sourceID, sourceDigest: digest, sourceGeneration: 1, candidateRevision: 1,
                mentionID: "m1", ownerIdentityID: ada.id, ownerIdentityRevision: 1))
            XCTFail("A conflicting owner mapping replaced the original decision")
        } catch { }
        let project = GraphOwnerIdentity(id: UUID(), kind: .project, name: "Garden", aliases: [])
        _ = try await owner.saveIdentity(project, expectedRevision: nil)
        do {
            try await owner.acceptJournalMention(.init(sourceID: sourceID, sourceDigest: digest, sourceGeneration: 1, candidateRevision: 1,
                mentionID: "m2", ownerIdentityID: project.id, ownerIdentityRevision: 1))
            XCTFail("A person mention mapped to an incompatible project")
        } catch { }
        try await owner.acceptJournalMention(mention2)
        let evidence = GraphOwnerEvidence(sourceID: sourceID, sourceDigest: digest, assertionID: fact.id, excerpt: body, sourceGeneration: 1)
        let selection = GraphJournalRelationshipSelection(sourceID: sourceID, sourceGeneration: 1, candidateRevision: 1,
            subjectID: "m1", objectID: "m2", predicate: "works with", excerpt: body)
        func relation(id: UUID) -> GraphOwnerRelationship {
            GraphOwnerRelationship(id: id, subjectID: maya.id, subjectRevision: 1, predicate: "works with",
                                   objectID: ada.id, objectRevision: 1, evidence: [evidence])
        }
        let accepted = relation(id: UUID())
        _ = try await owner.saveRelationship(accepted, expectedRevision: nil, journalSelection: selection) { _ in }
        do {
            _ = try await owner.saveRelationship(relation(id: UUID()), expectedRevision: nil, journalSelection: selection) { _ in }
            XCTFail("A consumed suggestion created a duplicate relationship")
        } catch { }

        _ = try await owner.saveIdentity(.init(id: maya.id, kind: .person, name: "Maya updated", aliases: []), expectedRevision: 1)
        let refreshed = GraphJournalMentionSelection(sourceID: sourceID, sourceDigest: digest, sourceGeneration: 1, candidateRevision: 1,
            mentionID: "m1", ownerIdentityID: maya.id, ownerIdentityRevision: 2)
        try await owner.acceptJournalMention(refreshed, expectedDecisionRevision: 1)
        do {
            try await owner.acceptJournalMention(refreshed, expectedDecisionRevision: 1)
            XCTFail("Stale mapping revision accepted")
        } catch { }
        let updated = GraphOwnerRelationship(id: accepted.id, subjectID: maya.id, subjectRevision: 2,
            predicate: "works with", objectID: ada.id, objectRevision: 1, evidence: [evidence])
        _ = try await owner.saveRelationship(updated, expectedRevision: 1, journalSelection: selection) { _ in }

        func updateJournal(_ fields: [String: Any]) async throws {
            var payload = fields
            payload["graphSourceGeneration"] = FieldValue.increment(Int64(1))
            let batch = db.batch()
            batch.updateData(payload, forDocument: journalRef)
            batch.updateData(GraphSourceRegistry.updateFields(deleted: false), forDocument: registryRef)
            try await batch.commit()
        }

        // Same timestamp does not make a changed plaintext digest acceptable.
        try await updateJournal(["content": try cipher.sealed("Maya and Ada did not start the garden.", "journals.content")])
        do {
            try await candidateRepo.save(candidates, source: candidateSource) {}
            XCTFail("Edited source accepted the old candidate digest")
        } catch { }
        do {
            _ = try await owner.saveRelationship(relation(id: UUID()), expectedRevision: nil, journalSelection: selection) { _ in }
            XCTFail("Edited source accepted with stale evidence")
        } catch { }
        try await updateJournal(["content": try cipher.sealed(body, "journals.content")])
        try await candidateRepo.invalidate(source: candidateSource)
        do {
            _ = try await owner.saveRelationship(relation(id: UUID()), expectedRevision: nil, journalSelection: selection) { _ in }
            XCTFail("Tombstoned candidate accepted")
        } catch { }
        let revisedBody = "Maya and Ada planted a new garden."
        try await updateJournal(["content": try cipher.sealed(revisedBody, "journals.content")])
        let revisedDigest = try GraphEvidenceSource.make(sourceID: sourceID,
            passages: [.init(id: "body", text: revisedBody)]).digest
        let revisedSource = GraphCandidateSource(sourceID: sourceID, revision: 1,
            sourceDigest: revisedDigest, userPassages: [revisedBody], sourceGeneration: 4)
        let revised = GraphCandidateRecord(version: 1, sourceID: sourceID, sourceRevision: 1, sourceDigest: revisedDigest,
            mentions: [.init(id: "m1", kind: .person, surface: "Maya", excerpt: revisedBody),
                       .init(id: "m2", kind: .person, surface: "Ada", excerpt: revisedBody)],
            relationships: [.init(subjectID: "m1", predicate: "works with", objectID: "m2", excerpt: revisedBody)], sourceGeneration: 4)
        try await candidateRepo.save(revised, source: revisedSource) {}
        let reloaded = try await candidateRepo.load(source: revisedSource) {}
        XCTAssertEqual(reloaded, revised, "a distinct digest is not a stale revision even at the same timestamp")
        _ = try await owner.deleteIdentity(id: ada.id, expectedRevision: 1)
        do {
            _ = try await owner.relationship(id: accepted.id) { _ in }
            XCTFail("Relationship exposed after endpoint deletion")
        } catch { }
        // Same body/digest at a later generation must reject the stale request.
        try await updateJournal([:])
        do {
            try await candidateRepo.save(revised, source: revisedSource) {}
            XCTFail("A same-text later generation accepted an old candidate")
        } catch { }
        do {
            _ = try await candidateRepo.load(source: revisedSource) {}
            XCTFail("A same-text later generation exposed an old candidate")
        } catch { }
        try await db.terminate()
        _ = await app.delete()
    }
}

private final class GraphOwnerEmulatorSecrets: SecretStore {
    private var values: [String: Data] = [:]
    func data(for account: String) -> Data? { values[account] }
    func set(_ data: Data, for account: String) { values[account] = data }
    func remove(for account: String) { values.removeValue(forKey: account) }
}

@MainActor private final class GraphOwnerEmulatorIdentity: AuthService {
    var currentUserId: String?
    init(uid: String) { currentUserId = uid }
    var currentUserInfo: AuthUserInfo? { nil }
    func authStateStream() -> AsyncStream<String?> { AsyncStream { $0.yield(currentUserId) } }
    func signInWithApple() async throws { throw AuthServiceError.notImplemented("fixture") }
    func signInWithGoogle() async throws { throw AuthServiceError.notImplemented("fixture") }
    func signInWithWallet() async throws { throw AuthServiceError.notImplemented("fixture") }
    func signIn(email: String, password: String) async throws { throw AuthServiceError.notImplemented("fixture") }
    func createAccount(email: String, password: String) async throws { throw AuthServiceError.notImplemented("fixture") }
    func sendPasswordReset(email: String) async throws { throw AuthServiceError.notImplemented("fixture") }
    func linkWallet() async throws -> String { throw AuthServiceError.notImplemented("fixture") }
    func signOut() throws { currentUserId = nil }
    func deleteAccount() async throws { currentUserId = nil }
}
