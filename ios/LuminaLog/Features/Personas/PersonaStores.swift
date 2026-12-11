import Foundation

/// Remembers the last sharing choice per persona.
struct PersonaSharingStore {
    private let defaults: UserDefaults
    private let prefix = "persona.sharing."

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private func key(_ personaId: String, accountID: String?) -> String {
        guard let accountID else { return prefix + personaId }
        return prefix + Data(accountID.utf8).base64EncodedString() + "." + personaId
    }

    func sharing(for personaId: String, accountID: String? = nil) -> PersonaSharing {
        if let data = defaults.data(forKey: key(personaId, accountID: accountID)),
           let saved = try? JSONDecoder().decode(PersonaSharing.self, from: data) { return saved }
        if accountID != nil, let data = defaults.data(forKey: key(personaId, accountID: nil)),
           var legacy = try? JSONDecoder().decode(PersonaSharing.self, from: data) {
            legacy.pastConversations = false
            return legacy
        }
        return PersonaSharing()
    }

    func save(_ sharing: PersonaSharing, for personaId: String, accountID: String? = nil) {
        guard let data = try? JSONEncoder().encode(sharing) else { return }
        defaults.set(data, forKey: key(personaId, accountID: accountID))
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
