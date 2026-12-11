import Foundation
import OSLog
import FirebaseFirestore

/// Thrown when an encrypted write is attempted before the user's key is loaded.
enum CryptoUnavailableError: LocalizedError {
    case keyNotLoaded
    var errorDescription: String? {
        switch self {
        case .keyNotLoaded: return "Your secure key is not ready yet. Try again in a moment."
        }
    }
}

/// Shared contract for `userFacts/{uid}/graphSourceRegistry/{registryId}`.
/// Pairs every journal and chat document with a durable incarnation + monotonic
/// generation + tombstone record so deleted/recreated IDs can never match stale
/// graph evidence or candidates.
enum GraphSourceRegistry {
    static let collectionName = "graphSourceRegistry"

    static func journalRegistryID(_ journalId: String) -> String {
        "journal_" + journalId
    }

    static func chatRegistryID(_ chatId: String) -> String {
        "chat_" + chatId
    }

    static func journalDocument(db: Firestore, uid: String, journalId: String) -> DocumentReference {
        db.collection("userFacts").document(uid).collection(collectionName).document(journalRegistryID(journalId))
    }

    static func chatDocument(db: Firestore, uid: String, chatId: String) -> DocumentReference {
        db.collection("userFacts").document(uid).collection(collectionName).document(chatRegistryID(chatId))
    }

    static func newIncarnation() -> String {
        UUID().uuidString.lowercased()
    }

    static func isValidIncarnation(_ value: String) -> Bool {
        guard let uuid = UUID(uuidString: value) else { return false }
        return uuid.uuidString.lowercased() == value
    }

    static func createFields(incarnation: String, generation: Int64 = 1) -> [String: Any] {
        [
            "incarnation": incarnation,
            "generation": generation,
            "deleted": false,
        ]
    }

    static func updateFields(deleted: Bool = false) -> [String: Any] {
        [
            "generation": FieldValue.increment(Int64(1)),
            "deleted": deleted,
        ]
    }
}

/// `JournalRepository` backed by the top-level `journals` collection,
/// always filtered by the signed-in user's id (spec §3).
///
/// Note: the recent-entries query (`userId ==` + `order by createdAt desc`)
/// requires a Firestore composite index (see README).
@MainActor
final class FirestoreJournalRepository: JournalRepository {

    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "firestore")

    private let db: Firestore
    private let auth: AuthService
    private let keys: UserKeyStore

    init(auth: AuthService, keys: UserKeyStore, db: Firestore = .firestore()) {
        self.auth = auth
        self.keys = keys
        self.db = db
    }

    private var journals: CollectionReference {
        db.collection("journals")
    }

    // MARK: - JournalRepository

    func recentEntries(limit: Int) -> AsyncStream<[JournalEntry]> {
        AsyncStream { continuation in
            guard let uid = self.auth.currentUserId else {
                continuation.yield([])
                continuation.finish()
                return
            }
            let listener = self.journals
                .whereField("userId", isEqualTo: uid)
                .order(by: "createdAt", descending: true)
                .limit(to: limit)
                .addSnapshotListener { snapshot, error in
                    guard let snapshot else {
                        // Keep the stream alive; the listener recovers on the
                        // next good snapshot (see protocol stream convention).
                        Self.logger.error("""
                        recentEntries listener error (journals where userId == \(uid, privacy: .private) \
                        order by createdAt desc limit \(limit)): \
                        \(error?.localizedDescription ?? "unknown", privacy: .public)
                        """)
                        return
                    }
                    guard let cipher = self.keys.currentCipher else {
                        continuation.yield([]); return
                    }
                    let entries = snapshot.documents.compactMap {
                        JournalEntry(documentId: $0.documentID, data: $0.data(), cipher: cipher)
                    }
                    continuation.yield(entries)
                }
            continuation.onTermination = { _ in listener.remove() }
        }
    }

    func entriesToday(timezone: TimeZone) -> AsyncStream<[JournalEntry]> {
        AsyncStream { continuation in
            guard let uid = self.auth.currentUserId else {
                continuation.yield([])
                continuation.finish()
                return
            }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timezone
            let startOfDay = calendar.startOfDay(for: Date())
            let listener = self.journals
                .whereField("userId", isEqualTo: uid)
                .whereField("createdAt", isGreaterThanOrEqualTo: Timestamp(date: startOfDay))
                .order(by: "createdAt", descending: true)
                .addSnapshotListener { snapshot, error in
                    guard let snapshot else {
                        // Keep the stream alive; the listener recovers on the
                        // next good snapshot (see protocol stream convention).
                        Self.logger.error("""
                        entriesToday listener error (journals where userId == \(uid, privacy: .private) \
                        createdAt >= startOfDay order by createdAt desc): \
                        \(error?.localizedDescription ?? "unknown", privacy: .public)
                        """)
                        return
                    }
                    guard let cipher = self.keys.currentCipher else {
                        continuation.yield([]); return
                    }
                    let entries = snapshot.documents.compactMap {
                        JournalEntry(documentId: $0.documentID, data: $0.data(), cipher: cipher)
                    }
                    continuation.yield(entries)
                }
            continuation.onTermination = { _ in listener.remove() }
        }
    }

    func entries(after: Date?, limit: Int) async throws -> [JournalEntry] {
        guard let uid = auth.currentUserId else { return [] }
        var query: Query = journals
            .whereField("userId", isEqualTo: uid)
            .order(by: "createdAt", descending: true)
        if let after {
            query = query.whereField("createdAt", isLessThan: Timestamp(date: after))
        }
        guard let cipher = keys.currentCipher else { return [] }
        let snapshot = try await query.limit(to: limit).getDocuments()
        return snapshot.documents.compactMap {
            JournalEntry(documentId: $0.documentID, data: $0.data(), cipher: cipher)
        }
    }

    func cachedEntries(accountID: String, focalID: String?) async throws -> [JournalEntry] {
        guard auth.currentUserId == accountID, keys.ownerID == accountID else { throw LocalConversationError.unavailable }
        let recent = try await journals.whereField("userId", isEqualTo: accountID)
            .order(by: "createdAt", descending: true).getDocuments(source: .cache)
        var documents: [DocumentSnapshot] = recent.documents
        if let focalID, !focalID.isEmpty, !focalID.contains("/"), !documents.contains(where: { $0.documentID == focalID }),
           let focal = try? await journals.document(focalID).getDocument(source: .cache) {
            documents.append(focal)
        }
        guard auth.currentUserId == accountID, keys.ownerID == accountID, let cipher = keys.currentCipher else {
            throw LocalConversationError.unavailable
        }
        return documents.compactMap { doc in
            guard let data = doc.data(), data["userId"] as? String == accountID else { return nil }
            return JournalEntry(documentId: doc.documentID, data: data, cipher: cipher)
        }
    }

    func fetchAllEntries() async throws -> [JournalEntry] {
        guard let uid = auth.currentUserId else { return [] }
        guard let cipher = keys.currentCipher else { return [] }
        let snapshot = try await journals
            .whereField("userId", isEqualTo: uid)
            .order(by: "createdAt", descending: true)
            .getDocuments()
        return snapshot.documents.compactMap {
            JournalEntry(documentId: $0.documentID, data: $0.data(), cipher: cipher)
        }
    }

    func fetchAllEntriesWithSource() async throws -> (entries: [JournalEntry], isFromServer: Bool) {
        guard let uid = auth.currentUserId, let cipher = keys.currentCipher else { return ([], false) }
        let snapshot = try await journals
            .whereField("userId", isEqualTo: uid)
            .order(by: "createdAt", descending: true)
            .getDocuments()
        let entries = snapshot.documents.compactMap {
            JournalEntry(documentId: $0.documentID, data: $0.data(), cipher: cipher)
        }
        // Confirmed only when the server answered and every doc decoded: a dropped
        // doc would otherwise look missing to whole-corpus sweeps.
        let confirmed = !snapshot.metadata.isFromCache && entries.count == snapshot.documents.count
        return (entries, confirmed)
    }

    func entry(id: String) -> AsyncStream<JournalEntry?> {
        AsyncStream { continuation in
            let listener = self.journals.document(id)
                .addSnapshotListener { snapshot, error in
                    guard let snapshot else {
                        // Keep the stream alive; the listener recovers on the
                        // next good snapshot (see protocol stream convention).
                        Self.logger.error("""
                        entry listener error (journals/\(id, privacy: .private)): \
                        \(error?.localizedDescription ?? "unknown", privacy: .public)
                        """)
                        return
                    }
                    guard let cipher = self.keys.currentCipher else {
                        continuation.yield(nil); return
                    }
                    if let data = snapshot.data() {
                        continuation.yield(JournalEntry(documentId: snapshot.documentID, data: data, cipher: cipher))
                    } else {
                        continuation.yield(nil)
                    }
                }
            continuation.onTermination = { _ in listener.remove() }
        }
    }

    func save(_ entry: JournalEntry) async throws {
        guard let userId = auth.currentUserId, userId == entry.userId,
              keys.ownerID == userId, let cipher = keys.currentCipher else {
            throw CryptoUnavailableError.keyNotLoaded
        }
        // `merge: true` on updates (not a full replace): the background pipeline
        // re-saves an entry on every status transition with a fresh `JournalEntry`
        // whose AI fields are nil, and `firestoreData` omits `summary`/`insights`/
        // `prompts` when nil. Checking the owner-scoped `graphSourceRegistry` doc
        // inside the transaction distinguishes initial creation from subsequent
        // status saves without reading a non-existent `journals/{id}` doc (which
        // Firestore rules deny) and prevents resurrecting a tombstoned entry.
        var data = try entry.firestoreData(cipher: cipher)
        if entry.processingError == nil { data["processingError"] = FieldValue.delete() }
        let journalRef = journals.document(entry.id)
        let registryRef = GraphSourceRegistry.journalDocument(db: db, uid: entry.userId, journalId: entry.id)
        _ = try await db.runTransaction { transaction, errorPointer -> Any? in
            do {
                let registrySnapshot = try transaction.getDocument(registryRef)
                var payload = data
                if registrySnapshot.exists {
                    if registrySnapshot.data()?["deleted"] as? Bool == true {
                        throw JournalRepositoryError.entryNotFound(id: entry.id)
                    }
                    payload["graphSourceGeneration"] = FieldValue.increment(Int64(1))
                    transaction.setData(payload, forDocument: journalRef, merge: true)
                    transaction.updateData(GraphSourceRegistry.updateFields(deleted: false), forDocument: registryRef)
                } else {
                    let incarnation = GraphSourceRegistry.newIncarnation()
                    payload["graphSourceIncarnation"] = incarnation
                    payload["graphSourceGeneration"] = Int64(1)
                    transaction.setData(payload, forDocument: journalRef)
                    transaction.setData(GraphSourceRegistry.createFields(incarnation: incarnation), forDocument: registryRef)
                }
                return nil
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
        }
    }

    func updateAIFields(
        id: String,
        title: String?,
        summary: AIGeneration?,
        insights: AIGeneration?,
        prompts: AIPrompts?
    ) async throws {
        guard let cipher = keys.currentCipher else { throw CryptoUnavailableError.keyNotLoaded }
        guard let uid = auth.currentUserId else { throw AuthServiceError.notSignedIn }
        var payload: [String: Any] = [:]
        if let title, !title.isEmpty { payload["title"] = try cipher.sealed(title, "journals.title") }
        if let summary { payload["summary"] = try summary.firestoreData(cipher: cipher, context: "journals.summary") }
        if let insights { payload["insights"] = try insights.firestoreData(cipher: cipher, context: "journals.insights") }
        if let prompts { payload["prompts"] = try prompts.firestoreData(cipher: cipher) }
        guard !payload.isEmpty else { return }
        payload["graphSourceGeneration"] = FieldValue.increment(Int64(1))
        // Apply the write locally and return WITHOUT awaiting the backend ack.
        // Firestore applies the mutation to the local cache synchronously and fires
        // local snapshot listeners immediately; only durability is asynchronous.
        // Awaiting the ack here (the async `updateData`) hangs the caller — and the
        // summary/insights/prompts spinner, which gates on this write completing —
        // whenever `firestore.googleapis.com` is unreachable while our own API is
        // reachable, even though the local write already succeeded. Durability
        // flushes in the background; a genuine failure (including `notFound` if the
        // entry was deleted mid-generation — benign, the live stream nulls it out)
        // is logged, not surfaced. `updateData` (unlike `setData`) never resurrects
        // a deleted document. This scoping is deliberate: AI fields are the only
        // write whose UI gates on the ack.
        let batch = db.batch()
        batch.updateData(payload, forDocument: journals.document(id))
        batch.updateData(GraphSourceRegistry.updateFields(deleted: false),
                         forDocument: GraphSourceRegistry.journalDocument(db: db, uid: uid, journalId: id))
        batch.commit { error in
            if let error {
                Self.logger.error("""
                updateAIFields background flush failed (journals/\(id, privacy: .private)): \
                \(error.localizedDescription, privacy: .public)
                """)
            }
        }
    }

    func updateCognitiveMap(id: String, map: CognitiveMapGeneration) async throws {
        guard let cipher = keys.currentCipher else { throw CryptoUnavailableError.keyNotLoaded }
        guard let uid = auth.currentUserId else { throw AuthServiceError.notSignedIn }
        let payload: [String: Any] = [
            "cognitiveMap": try map.firestoreData(cipher: cipher),
            "graphSourceGeneration": FieldValue.increment(Int64(1)),
        ]
        // Same fire-and-forget shape as updateAIFields: Firestore applies the mutation
        // to the local cache synchronously and fires local listeners immediately, so
        // the Map tab lights up without waiting on durability. `updateData` (unlike
        // `setData`) never resurrects a deleted document, which matters because
        // generation is async and the entry can be deleted while a map is in flight.
        let batch = db.batch()
        batch.updateData(payload, forDocument: journals.document(id))
        batch.updateData(GraphSourceRegistry.updateFields(deleted: false),
                         forDocument: GraphSourceRegistry.journalDocument(db: db, uid: uid, journalId: id))
        batch.commit { error in
            if let error {
                Self.logger.error("""
                updateCognitiveMap background flush failed (journals/\(id, privacy: .private)): \
                \(error.localizedDescription, privacy: .public)
                """)
            }
        }
    }

    func updateContent(
        id: String,
        content: String,
        wordCount: Int,
        contentEditedAt: Date,
        appendedMedia: [MediaItem]
    ) async throws {
        guard let cipher = keys.currentCipher else { throw CryptoUnavailableError.keyNotLoaded }
        guard let uid = auth.currentUserId else { throw AuthServiceError.notSignedIn }
        var payload: [String: Any] = [
            "content": try cipher.sealed(content, "journals.content"),
            "graphSourceGeneration": FieldValue.increment(Int64(1)),
            "wordCount": wordCount,
            "contentEditedAt": Timestamp(date: contentEditedAt),
            "updatedAt": FieldValue.serverTimestamp(),
        ]
        if !appendedMedia.isEmpty {
            // Media metadata (s3Key/kind/duration) is not field-encrypted; only
            // the S3 bytes are. arrayUnion appends without clobbering existing media.
            payload["media"] = FieldValue.arrayUnion(appendedMedia.map(\.firestoreData))
        }
        let batch = db.batch()
        batch.updateData(payload, forDocument: journals.document(id))
        batch.updateData(GraphSourceRegistry.updateFields(deleted: false),
                         forDocument: GraphSourceRegistry.journalDocument(db: db, uid: uid, journalId: id))
        do {
            try await batch.commit()
        } catch let error as NSError
            where error.domain == FirestoreErrorDomain
                && error.code == FirestoreErrorCode.notFound.rawValue {
            throw JournalRepositoryError.entryNotFound(id: id)
        }
    }

    func applyEntryEdit(
        id: String,
        title: String,
        content: String,
        wordCount: Int,
        contentEditedAt: Date?,
        edit: EditRecord
    ) async throws {
        guard let cipher = keys.currentCipher else { throw CryptoUnavailableError.keyNotLoaded }
        guard let uid = auth.currentUserId else { throw AuthServiceError.notSignedIn }
        var payload: [String: Any] = [
            "title": try cipher.sealed(title, "journals.title"),
            "content": try cipher.sealed(content, "journals.content"),
            "graphSourceGeneration": FieldValue.increment(Int64(1)),
            "wordCount": wordCount,
            "updatedAt": FieldValue.serverTimestamp(),
            "editHistory": FieldValue.arrayUnion([edit.firestoreData]),
        ]
        if let contentEditedAt {
            payload["contentEditedAt"] = Timestamp(date: contentEditedAt)
        }
        let batch = db.batch()
        batch.updateData(payload, forDocument: journals.document(id))
        batch.updateData(GraphSourceRegistry.updateFields(deleted: false),
                         forDocument: GraphSourceRegistry.journalDocument(db: db, uid: uid, journalId: id))
        do {
            try await batch.commit()
        } catch let error as NSError
            where error.domain == FirestoreErrorDomain
                && error.code == FirestoreErrorCode.notFound.rawValue {
            throw JournalRepositoryError.entryNotFound(id: id)
        }
    }

    func delete(id: String) async throws {
        guard let uid = auth.currentUserId else { throw AuthServiceError.notSignedIn }
        let batch = db.batch()
        batch.deleteDocument(journals.document(id))
        batch.updateData(GraphSourceRegistry.updateFields(deleted: true),
                         forDocument: GraphSourceRegistry.journalDocument(db: db, uid: uid, journalId: id))
        try await batch.commit()
    }

    func setExcludeFromShare(entryId: String, value: Bool) async throws {
        guard let uid = auth.currentUserId else { throw AuthServiceError.notSignedIn }
        let batch = db.batch()
        batch.updateData([
            "excludeFromShare": value,
            "graphSourceGeneration": FieldValue.increment(Int64(1)),
        ], forDocument: journals.document(entryId))
        batch.updateData(GraphSourceRegistry.updateFields(deleted: false),
                         forDocument: GraphSourceRegistry.journalDocument(db: db, uid: uid, journalId: entryId))
        try await batch.commit()
    }

    func countEntries(on date: Date, excluding draftId: String) async throws -> Int {
        guard let uid = auth.currentUserId else { return 0 }
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: date)
        guard let end = calendar.date(byAdding: .day, value: 1, to: start) else { return 0 }
        let snapshot = try await journals
            .whereField("userId", isEqualTo: uid)
            .whereField("createdAt", isGreaterThanOrEqualTo: Timestamp(date: start))
            .whereField("createdAt", isLessThan: Timestamp(date: end))
            .getDocuments()
        return snapshot.documents.filter { $0.documentID != draftId }.count
    }
}
