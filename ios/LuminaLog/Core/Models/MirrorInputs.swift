import Foundation

/// One journal entry exactly as it was sent to the model for a Mirror batch:
/// the excerpt, not the entry's current text, which may have been edited since.
struct MirrorSource: Codable, Equatable, Sendable {
    let id: String
    let type: String
    let title: String
    let createdAt: Date
    let content: String
}

/// The exact prompt `/v1/ai/daily-mirror` sent to the model. Absent from older servers.
struct MirrorPrompt: Decodable, Equatable, Sendable {
    let system: String
    let user: String
    let model: String
    let attempts: Int
    /// Raw slot names whose text is canned fallback, not model output.
    let fallbackSlots: [String]
}

/// Everything that went into one day's Mirror batch, stored client-encrypted at
/// `dailyEncouragements/{uid}/inputs/{dateKey}`. The three messages of that day
/// share it. `system`/`user`/`model`/`attempts` are nil when the server predates
/// the `prompt` field.
struct MirrorInputs: Equatable, Sendable {
    var dateKey: String
    var sources: [MirrorSource]
    var system: String?
    var user: String?
    var model: String?
    var attempts: Int?
    var fallbackSlots: [TimeOfDay]
    var createdAt: Date
    var carousel: MirrorCarousel? = nil
}

struct MirrorCarousel: Codable, Equatable, Sendable {
    let theme: String
    let story: String
    let photo: Photo?
    var cardThemes: [String]? = nil
    var shareCaptions: [String]? = nil

    struct Photo: Codable, Equatable, Sendable {
        let imageUrl: String
        let photographerName: String
        let photographerUrl: String

        var url: URL? {
            guard let url = URL(string: imageUrl), url.scheme == "https",
                  url.host == "images.unsplash.com", url.user == nil, url.port == nil else { return nil }
            return url
        }
    }
}

enum MirrorSelection {
    static func entries(_ entries: [JournalEntry], owner: String, since: Date, now: Date) -> [JournalEntry] {
        entries.filter {
            $0.userId == owner && !$0.excludeFromShare && $0.createdAt >= since && $0.createdAt <= now
                && ($0.processingStatus == nil || $0.processingStatus == .ready)
                && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.sorted { $0.createdAt > $1.createdAt }
    }

    static func budgeted(_ sources: [MirrorSource]) -> [MirrorSource] {
        let length = min(800, 24_000 / max(1, sources.count))
        return sources.sorted { $0.createdAt > $1.createdAt }.map {
            MirrorSource(id: $0.id, type: $0.type, title: String($0.title.prefix(80)), createdAt: $0.createdAt,
                         content: String($0.content.prefix(length)))
        }
    }

    static func eligible(_ chat: Chat, owner: String, since: Date, entryIDs: Set<String>) -> Bool {
        chat.userId == owner && chat.sharesContext && !chat.isTemporary && chat.lastMessageAt >= since
            && (chat.journalId.map(entryIDs.contains) ?? true)
    }

    static func source(_ chat: Chat, messages: [ChatMessage], since: Date, now: Date) -> MirrorSource? {
        let turns = messages.filter {
            $0.role == .user && $0.createdAt >= since && $0.createdAt <= now
                && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard let last = turns.last else { return nil }
        return MirrorSource(id: "chat:" + chat.id, type: "conversation", title: "Persona conversation",
                            createdAt: last.createdAt, content: String(turns.suffix(6).map(\.text).joined(separator: "\n").suffix(800)))
    }
}
