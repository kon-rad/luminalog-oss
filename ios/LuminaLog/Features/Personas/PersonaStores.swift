import Foundation

/// Remembers the last sharing choice per persona.
struct PersonaSharingStore {
    private let defaults: UserDefaults
    private let prefix = "persona.sharing."

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func sharing(for personaId: String) -> PersonaSharing {
        guard let data = defaults.data(forKey: prefix + personaId),
              let saved = try? JSONDecoder().decode(PersonaSharing.self, from: data) else {
            return PersonaSharing()
        }
        return saved
    }

    func save(_ sharing: PersonaSharing, for personaId: String) {
        guard let data = try? JSONEncoder().encode(sharing) else { return }
        defaults.set(data, forKey: prefix + personaId)
    }
}

/// One-time flags: the 18+ confirmation for companions and the first-chat sharing notice.
struct PersonaNoticeStore {
    private let defaults: UserDefaults
    private let ageKey = "persona.ageConfirmed"
    private let noticeKey = "persona.sharingNoticeSeen"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var isAgeConfirmed: Bool {
        get { defaults.bool(forKey: ageKey) }
        nonmutating set { defaults.set(newValue, forKey: ageKey) }
    }

    var hasSeenSharingNotice: Bool {
        get { defaults.bool(forKey: noticeKey) }
        nonmutating set { defaults.set(newValue, forKey: noticeKey) }
    }
}

/// A persona chat or call the user asked to start. Held by `RootView` for the chat/call integration.
struct PersonaConversationRequest: Identifiable, Equatable {
    let id = UUID()
    let context: PersonaContext
    let kind: ChatKind
}
