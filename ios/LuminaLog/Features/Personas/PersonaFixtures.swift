import Foundation

/// Fixture personas for previews, screenshot mode and tests.
enum PersonaFixtures {

    static func make(
        id: String, name: String, tagline: String, category: String, kind: String = "historical",
        ageGate: Bool = false, isFavorite: Bool = false, sortOrder: Int = 0
    ) -> Persona {
        Persona(
            id: id, name: name, tagline: tagline,
            description: "\(name) shares a distinct way of thinking, drawn from public writing and recorded work.",
            category: category, tags: [], kind: kind, gender: "unspecified",
            isFictional: kind == "fictional" || kind == "companion", ageGate: ageGate,
            openingLine: "Hello. What is on your mind?", avatarURL: nil,
            voiceId: "voice-\(id)", voiceProvider: "venice", sortOrder: sortOrder, isFavorite: isFavorite
        )
    }

    static let curie = make(id: "marie-curie", name: "Marie Curie", tagline: "Persistence in the lab", category: "Scientists and Thinkers", sortOrder: 1)
    static let marcus = make(id: "marcus-aurelius", name: "Marcus Aurelius", tagline: "Stoic discipline for hard days", category: "Spiritual and Wellness", isFavorite: true, sortOrder: 2)
    static let coach = make(id: "calm-coach", name: "Sam the Coach", tagline: "Practical accountability", category: "Mentors and Coaches", kind: "fictional", sortOrder: 3)
    static let sherlock = make(id: "sherlock", name: "Sherlock Holmes", tagline: "Observe, then deduce", category: "Fictional Characters", kind: "fictional", sortOrder: 4)
    static let companion = make(id: "mia", name: "Mia", tagline: "A warm, curious companion", category: "Companions", kind: "companion", ageGate: true, sortOrder: 5)
    static let founder = make(id: "founder", name: "A Founder Mentor", tagline: "Build slowly, ship honestly", category: "Entrepreneurs and Leaders", kind: "living", sortOrder: 6)

    static let all: [Persona] = [curie, marcus, coach, sherlock, companion, founder]
}
