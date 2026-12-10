import Foundation

/// Outcome of tapping Chat or Call.
enum PersonaStartDecision: Equatable {
    /// A companion and the user has not yet confirmed they are 18 or older.
    case needsAgeConfirmation
    case proceed(PersonaContext)
}

@MainActor
final class PersonaDetailViewModel: ObservableObject {

    @Published var sharing: PersonaSharing {
        didSet { sharingStore.save(sharing, for: persona.id) }
    }

    private(set) var persona: Persona
    private let sharingStore: PersonaSharingStore
    private let noticeStore: PersonaNoticeStore

    init(persona: Persona, sharingStore: PersonaSharingStore = PersonaSharingStore(), noticeStore: PersonaNoticeStore = PersonaNoticeStore()) {
        self.persona = persona
        self.sharingStore = sharingStore
        self.noticeStore = noticeStore
        self.sharing = sharingStore.sharing(for: persona.id)
    }

    /// Keep only this account's conversations with the selected persona.
    static func history(_ chats: [Chat], personaID: String, userID: String) -> [Chat] {
        chats.filter { $0.userId == userID && $0.persona?.personaId == personaID }
            .sorted { $0.lastMessageAt > $1.lastMessageAt }
    }

    func update(persona: Persona) { self.persona = persona }

    var isRealPerson: Bool { persona.kind == "historical" || persona.kind == "living" }

    /// Shown for real-person simulations only. Fictional personas carry no label.
    var disclaimer: String? {
        isRealPerson ? "AI simulation inspired by \(persona.name), not the real person." : nil
    }

    /// The catalogue text with the source-app sentence removed.
    var displayDescription: String {
        persona.description
            .replacingOccurrences(of: " A fictional AI companion character from the WenGF app.", with: "")
            .replacingOccurrences(of: " A fictional AI companion character from the WenGF dating app.", with: "")
    }

    func decide() -> PersonaStartDecision {
        if persona.ageGate && !noticeStore.isAgeConfirmed { return .needsAgeConfirmation }
        return .proceed(PersonaContext(persona: persona, sharing: sharing))
    }

    func confirmAge() -> PersonaStartDecision {
        noticeStore.isAgeConfirmed = true
        return decide()
    }
}
