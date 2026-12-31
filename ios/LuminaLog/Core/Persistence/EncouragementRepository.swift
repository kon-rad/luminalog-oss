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
        if let carousel {
            let json = String(decoding: try Self.jsonEncoder().encode(carousel), as: UTF8.self)
            data["carousel"] = try cipher.sealed(json, "dailyEncouragementInputs.carousel")
        }
        if let system { data["system"] = try cipher.sealed(system, "dailyEncouragementInputs.system") }
        if let user { data["user"] = try cipher.sealed(user, "dailyEncouragementInputs.user") }
        if let model { data["model"] = model }
        if let attempts { data["attempts"] = attempts }
        return data
    }

    init(firestore data: [String: Any], dateKey: String, cipher: FieldCipher) throws {
        let json = try? cipher.opened(data["carousel"], "dailyEncouragementInputs.carousel")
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
        if let json { carousel = try? Self.jsonDecoder().decode(MirrorCarousel.self, from: Data(json.utf8)) }
    }
}
