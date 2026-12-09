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

    func update(persona: Persona) { self.persona = persona }

    var isRealPerson: Bool { persona.kind == "historical" || persona.kind == "living" }

    var disclaimer: String {
        isRealPerson
            ? "AI simulation inspired by \(persona.name), not the real person."
            : "Fictional AI character."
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
