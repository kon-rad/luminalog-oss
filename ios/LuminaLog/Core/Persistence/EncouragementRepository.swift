import Foundation
import FirebaseFirestore
import OSLog

protocol EncouragementRepository: AnyObject {
    /// Whether a batch was already generated for `dateKey` ("yyyy-MM-dd").
    /// Guards against a second AI call on the same day.
    func hasBatch(forDateKey dateKey: String) async throws -> Bool
    /// Persists a freshly generated day's echoes (up to one per time-of-day
    /// slot) and, when known, what went into generating them, in one write so a
    /// batch never exists without its inputs. The server holds no key, so the
    /// client owns persistence.
    func save(_ messages: [EncouragementMessage], inputs: MirrorInputs?) async throws
    /// Decrypt the focal echo and any available source excerpts strictly from the owner's device cache.
    @MainActor func cachedMirrorFocalText(accountID: String, id: String) async throws -> String?
    /// One echo by document id, or nil if it no longer exists.
    func message(id: String) async throws -> EncouragementMessage?
    /// The inputs recorded for `dateKey`'s batch, or nil for batches generated
    /// before inputs were recorded.
    func inputs(forDateKey dateKey: String) async throws -> MirrorInputs?
    /// Every echo generated for `dateKey`, in no particular order.
    func messages(forDateKey dateKey: String) async throws -> [EncouragementMessage]
    /// Records that `id` was scheduled into a slot firing at `date`.
    func markDelivered(id: String, at date: Date) async throws
    /// Up to `limit` messages already delivered at or before `now`, most recently
    /// delivered first. Pass the `deliveredAt` of the last message already loaded
    /// to page further back; nil loads the first page. Excludes messages merely
    /// scheduled for a later slot today, which carry a future `deliveredAt`
    /// (see `EncouragementMessage`'s doc comment on what "delivered" means).
    func recentDelivered(limit: Int, before now: Date, after lastDeliveredAt: Date?) async throws -> [EncouragementMessage]
}

extension EncouragementRepository {
    @MainActor func cachedMirrorFocalText(accountID: String, id: String) async throws -> String? { nil }
}

/// `EncouragementRepository` backed by `dailyEncouragements/{uid}/messages/{id}`.
///
/// Document ids embed the date then the time-of-day slot, so lexical id order
/// is chronological and a day's batch (or its existence) can be read with a
/// plain document-id prefix range, no composite index needed.
@MainActor
final class FirestoreEncouragementRepository: EncouragementRepository {

    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "encouragement")

    private let db: Firestore
    private let auth: AuthService
    private let keys: UserKeyStore

    init(auth: AuthService, keys: UserKeyStore, db: Firestore = .firestore()) {
        self.db = db
        self.auth = auth
        self.keys = keys
    }

    private func messagesCollection(_ uid: String) -> CollectionReference {
        db.collection("dailyEncouragements").document(uid).collection("messages")
    }

    private func inputsCollection(_ uid: String) -> CollectionReference {
        db.collection("dailyEncouragements").document(uid).collection("inputs")
    }

    /// Document ids for `dateKey` all start with `"{dateKey}_"`, so a prefix
    /// range finds them without scanning the whole collection.
    private func dateKeyRange(_ uid: String, _ dateKey: String) -> Query {
        messagesCollection(uid)
            .order(by: FieldPath.documentID())
            .start(at: ["\(dateKey)_"])
            .end(at: ["\(dateKey)_\u{f8ff}"])
    }

    func hasBatch(forDateKey dateKey: String) async throws -> Bool {
        guard let uid = auth.currentUserId else { return false }
        let snap = try await dateKeyRange(uid, dateKey).limit(to: 1).getDocuments()
        return !snap.documents.isEmpty
    }

    func save(_ messages: [EncouragementMessage], inputs: MirrorInputs?) async throws {
        guard let uid = auth.currentUserId, let cipher = keys.currentCipher else { return }
        let batch = db.batch()
        for message in messages {
            let ref = messagesCollection(uid).document(message.id)
            batch.setData(try message.firestoreData(cipher: cipher), forDocument: ref)
        }
        if let inputs {
            batch.setData(try inputs.firestoreData(cipher: cipher),
                          forDocument: inputsCollection(uid).document(inputs.dateKey))
        }
        try await batch.commit()
    }

    func cachedMirrorFocalText(accountID: String, id: String) async throws -> String? {
        guard auth.currentUserId == accountID, keys.ownerID == accountID else { throw LocalModelError.signedOut }
        let day = EncouragementIds.dateKeyPrefix(id)
        guard !day.isEmpty, !id.contains("/") else { return nil }
        let revision = keys.generation
        let echo = try? await messagesCollection(accountID).document(id).getDocument(source: .cache)
        let sources = try? await inputsCollection(accountID).document(day).getDocument(source: .cache)
        guard auth.currentUserId == accountID, keys.ownerID == accountID, keys.generation == revision,
              let cipher = keys.currentCipher else { throw LocalModelError.signedOut }
        guard let data = echo?.data(), let message = try? EncouragementMessage(firestore: data, id: id, cipher: cipher) else {
            return nil
        }
        let inputs = sources?.data().flatMap { try? MirrorInputs(firestore: $0, dateKey: day, cipher: cipher) }
        return MirrorChatContext.focalText(message: message, inputs: inputs)
    }

    func message(id: String) async throws -> EncouragementMessage? {
        guard let uid = auth.currentUserId, let cipher = keys.currentCipher else { return nil }
        let snap = try await messagesCollection(uid).document(id).getDocument()
        guard let data = snap.data() else { return nil }
        do {
            return try EncouragementMessage(firestore: data, id: id, cipher: cipher)
        } catch {
            // Treated as missing; log the doc id and error only, never content.
            Self.logger.error("Mirror message \(id, privacy: .public) failed to decode: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    func inputs(forDateKey dateKey: String) async throws -> MirrorInputs? {
        guard let uid = auth.currentUserId, let cipher = keys.currentCipher else { return nil }
        let snap = try await inputsCollection(uid).document(dateKey).getDocument()
        guard let data = snap.data() else { return nil }
        do {
            return try MirrorInputs(firestore: data, dateKey: dateKey, cipher: cipher)
        } catch {
            Self.logger.error("Mirror inputs \(dateKey, privacy: .public) failed to decode: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    func messages(forDateKey dateKey: String) async throws -> [EncouragementMessage] {
        guard let uid = auth.currentUserId, let cipher = keys.currentCipher else { return [] }
        let snap = try await dateKeyRange(uid, dateKey).getDocuments()
        return snap.documents.compactMap { doc in
            try? EncouragementMessage(firestore: doc.data(), id: doc.documentID, cipher: cipher)
        }
    }

    func markDelivered(id: String, at date: Date) async throws {
        guard let uid = auth.currentUserId else { return }
        try await messagesCollection(uid).document(id)
            .updateData(["deliveredAt": Timestamp(date: date)])
    }

    func recentDelivered(limit: Int, before now: Date, after lastDeliveredAt: Date?) async throws -> [EncouragementMessage] {
        guard let uid = auth.currentUserId, let cipher = keys.currentCipher else { return [] }
        // The inequality filter and the orderBy must share a field (Firestore
        // requirement), which also gives us the exclusion for free: an
        // undelivered message has no `deliveredAt` field at all, and a missing
        // field never satisfies `<=`, so it never matches this query.
        var query: Query = messagesCollection(uid)
            .whereField("deliveredAt", isLessThanOrEqualTo: Timestamp(date: now))
            .order(by: "deliveredAt", descending: true)
        if let lastDeliveredAt {
            query = query.start(after: [Timestamp(date: lastDeliveredAt)])
        }
        let snap = try await query.limit(to: limit).getDocuments()
        return snap.documents.compactMap { doc in
            try? EncouragementMessage(firestore: doc.data(), id: doc.documentID, cipher: cipher)
        }
    }
}

// MARK: - Encrypted Firestore mapping

/// Thrown when a stored document doesn't decode as a current-shape Echo
/// (e.g. a `title`/`body` document from before this feature's Mirror
/// redesign). Every read site wraps decoding in `try?`, so this just makes the
/// document silently skipped rather than mis-attributed to `.morning`.
private struct MalformedEncouragementDocument: Error {}

extension EncouragementMessage {

    /// Decrypts `text` (AAD `dailyEncouragements.text`); the timestamps and
    /// `timeOfDay` are plaintext. `id` is the Firestore document id.
    init(firestore data: [String: Any], id: String, cipher: FieldCipher) throws {
        guard let timeOfDay = TimeOfDay(rawValue: data["timeOfDay"] as? String ?? "") else {
            throw MalformedEncouragementDocument()
        }
        self.init(
            id: id,
            timeOfDay: timeOfDay,
            text: try cipher.opened(data["text"], "dailyEncouragements.text"),
            createdAt: (data["createdAt"] as? Timestamp)?.dateValue() ?? Date(timeIntervalSince1970: 0),
            deliveredAt: (data["deliveredAt"] as? Timestamp)?.dateValue()
        )
    }

    /// Seals `text` and passes the timestamps/`timeOfDay` through, producing the
    /// document body written under `dailyEncouragements/{uid}/messages/{id}`.
    /// `deliveredAt` is omitted entirely while queued (not written as `NSNull`):
    /// nothing queries for "field is absent" any more, and a genuinely missing
    /// field already fails `recentDelivered`'s `<=` filter the same way.
    func firestoreData(cipher: FieldCipher) throws -> [String: Any] {
        var data: [String: Any] = [
            "timeOfDay": timeOfDay.rawValue,
            "text": try cipher.sealed(text, "dailyEncouragements.text"),
            "createdAt": Timestamp(date: createdAt),
        ]
        if let deliveredAt {
            data["deliveredAt"] = Timestamp(date: deliveredAt)
        }
        return data
    }
}

// MARK: - Mirror inputs mapping

extension MirrorInputs {

    private static func jsonEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return encoder
    }

    private static func jsonDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }

    /// Seals the prompt strings and the sources (as one JSON string); the model
    /// name, attempt count, fallback slots and timestamp are plaintext metadata.
    func firestoreData(cipher: FieldCipher) throws -> [String: Any] {
        let sourcesJSON = String(decoding: try Self.jsonEncoder().encode(sources), as: UTF8.self)
        var data: [String: Any] = [
            "sources": try cipher.sealed(sourcesJSON, "dailyEncouragementInputs.sources"),
            "fallbackSlots": fallbackSlots.map(\.rawValue),
            "createdAt": Timestamp(date: createdAt),
        ]
        if let system { data["system"] = try cipher.sealed(system, "dailyEncouragementInputs.system") }
        if let user { data["user"] = try cipher.sealed(user, "dailyEncouragementInputs.user") }
        if let model { data["model"] = model }
        if let attempts { data["attempts"] = attempts }
        return data
    }

    init(firestore data: [String: Any], dateKey: String, cipher: FieldCipher) throws {
        let sourcesJSON = try cipher.opened(data["sources"], "dailyEncouragementInputs.sources")
        self.init(
            dateKey: dateKey,
            sources: try Self.jsonDecoder().decode([MirrorSource].self, from: Data(sourcesJSON.utf8)),
            system: try cipher.openedIfPresent(data["system"], "dailyEncouragementInputs.system"),
            user: try cipher.openedIfPresent(data["user"], "dailyEncouragementInputs.user"),
            model: data["model"] as? String,
            attempts: (data["attempts"] as? NSNumber)?.intValue,
            fallbackSlots: (data["fallbackSlots"] as? [String] ?? []).compactMap(TimeOfDay.init(rawValue:)),
            createdAt: (data["createdAt"] as? Timestamp)?.dateValue() ?? Date(timeIntervalSince1970: 0)
        )
    }
}
