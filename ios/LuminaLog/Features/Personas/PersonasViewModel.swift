import Foundation

@MainActor
final class PersonasViewModel: ObservableObject {

    enum Sort: String, CaseIterable {
        case new = "New", alphabetical = "A-Z", rating = "Rating", chats = "Chats"
    }

    /// Name of the first chip. Shows starred personas only.
    static let favoritesChip = "Favorites"

    @Published private(set) var personas: [Persona] = []
    @Published var selectedChip: String = PersonasViewModel.favoritesChip
    @Published var searchText = ""
    @Published var sort: Sort = .new
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var favoriteError: String?

    private let service: PersonaService

    init(service: PersonaService, initialChip: String = PersonasViewModel.favoritesChip) {
        self.service = service
        self.selectedChip = initialChip
    }

    var chips: [String] { [Self.favoritesChip] + PersonaConfig.categories }

    var filtered: [Persona] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return personas
            .filter { persona in
                if selectedChip == Self.favoritesChip { return persona.isFavorite }
                return persona.category == selectedChip
            }
            .filter { persona in
                guard !query.isEmpty else { return true }
                return persona.name.lowercased().contains(query)
                    || persona.tagline.lowercased().contains(query)
                    || persona.tags.contains { $0.lowercased().contains(query) }
            }
            .sorted { a, b in
                switch sort {
                case .new:
                    if a.createdAt != b.createdAt { return (a.createdAt ?? "") > (b.createdAt ?? "") }
                    return (a.sortOrder, a.name) < (b.sortOrder, b.name)
                case .alphabetical: return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
                case .rating:
                    if a.averageRating != b.averageRating { return (a.averageRating ?? -1) > (b.averageRating ?? -1) }
                    return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
                case .chats:
                    if (a.chatCount ?? 0) != (b.chatCount ?? 0) { return (a.chatCount ?? 0) > (b.chatCount ?? 0) }
                    return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
                }
            }
    }

    var hasAnyFavorite: Bool { personas.contains { $0.isFavorite } }

    func persona(id: String) -> Persona? { personas.first { $0.id == id } }

    func load() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            personas = try await service.list()
            // With no stars yet, open on the first category rather than an empty Favorites tab.
            if selectedChip == Self.favoritesChip, !hasAnyFavorite, let first = PersonaConfig.categories.first {
                selectedChip = first
            }
        } catch {
            errorMessage = "Couldn't load personas. Check your connection and try again."
        }
    }

    /// Flips the star immediately, then confirms with the server and rolls back on failure.
    func toggleFavorite(_ persona: Persona) async {
        guard let index = personas.firstIndex(where: { $0.id == persona.id }) else { return }
        let target = !personas[index].isFavorite
        personas[index].isFavorite = target
        favoriteError = nil
        do {
            try await service.setFavorite(id: persona.id, isFavorite: target)
        } catch {
            if let back = personas.firstIndex(where: { $0.id == persona.id }) {
                personas[back].isFavorite = !target
            }
            favoriteError = "Couldn't update your favorite. Try again."
        }
    }

    func dismissFavoriteError() { favoriteError = nil }
}
