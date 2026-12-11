import Foundation

/// Catalogue entry returned by `GET /personas`. The system prompt stays on the server.
struct Persona: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var tagline: String
    var description: String
    var category: String
    var tags: [String]
    var kind: String
    var gender: String
    var isFictional: Bool
    var ageGate: Bool
    var openingLine: String
    var avatarURL: String?
    var thumbnail: String? = nil
    /// Profile photos. Nil or empty on personas without a gallery.
    var images: [String]? = nil
    var voiceId: String
    var voiceProvider: String
    var sortOrder: Int
    var isFavorite: Bool
    var chatCount: Int? = nil
    var ratingCount: Int? = nil
    var ratingSum: Int? = nil
    var createdAt: String? = nil
}

extension Persona {
    var averageRating: Double? {
        guard let count = ratingCount, count > 0, let sum = ratingSum else { return nil }
        return Double(sum) / Double(count)
    }
    /// Every photo to show on the detail page, the avatar first.
    var gallery: [String] {
        var all = images ?? []
        if let avatarURL, !all.contains(avatarURL) { all.insert(avatarURL, at: 0) }
        return all
    }
    /// The image used for round avatars.
    var avatarImageURL: String? { thumbnail ?? avatarURL ?? images?.first }
}

enum PersonaConfig {
    static func shortCategory(_ category: String) -> String {
        switch category {
        case "Scientists and Thinkers": "Scientists"
        case "Entrepreneurs and Leaders": "Entrepreneurs"
        case "Mentors and Coaches": "Mentors"
        case "Spiritual and Wellness": "Spiritual"
        case "Fictional Characters": "Fictional"
        case "Celebrities and Creators": "Celebrities"
        default: category
        }
    }

    /// Mirrors the server's PERSONA_COLLECTION_SUFFIX. Drop it only when the feature ships.
    static let collectionSuffix = "_dev"
    static let categories = [
        "Scientists and Thinkers", "Entrepreneurs and Leaders", "Mentors and Coaches",
        "Spiritual and Wellness", "Fictional Characters", "Companions", "Celebrities and Creators",
    ]
}

/// The three things a user may share with a persona. Each defaults to on.
struct PersonaSharing: Codable, Equatable, Sendable {
    var memories = true
    var journalEntries = true
    var biography = true
    var pastConversations = false

    init(memories: Bool = true, journalEntries: Bool = true, biography: Bool = true, pastConversations: Bool = false) {
        self.memories = memories; self.journalEntries = journalEntries; self.biography = biography; self.pastConversations = pastConversations
    }
    private enum CodingKeys: String, CodingKey { case memories, journalEntries, biography, pastConversations }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        memories = try values.decodeIfPresent(Bool.self, forKey: .memories) ?? true
        journalEntries = try values.decodeIfPresent(Bool.self, forKey: .journalEntries) ?? true
        biography = try values.decodeIfPresent(Bool.self, forKey: .biography) ?? true
        pastConversations = try values.decodeIfPresent(Bool.self, forKey: .pastConversations) ?? false
    }
}

/// Carried into chat and call screens when a conversation is with a persona.
struct PersonaContext: Equatable, Sendable {
    var persona: Persona
    var sharing: PersonaSharing
}
