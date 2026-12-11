import Foundation

// MARK: - Protocol

/// Catalogue and favorites for AI personas. Backed by `GET /personas` and
/// `PUT|DELETE /personas/:id/favorite`.
@MainActor
protocol PersonaService: AnyObject {
    func list() async throws -> [Persona]
    func setFavorite(id: String, isFavorite: Bool) async throws
    func recordConversation(personaID: String, chatID: String, owner: String, rating: Int?) async
}


private struct PersonaListEnvelope: Decodable {
    let personas: [Persona]
}

private struct PersonaEmptyBody: Encodable {}
private struct PersonaActivityBody: Encodable { let rating: Int? }

// MARK: - ProxyPersonaService

@MainActor
final class ProxyPersonaService: PersonaService {

    private let api: ProxyAPIClient
    private let auth: AuthService
    private struct Pending: Codable, Equatable {
        var personaID: String
        var chatID: String
        var owner: String
        var rating: Int?
    }
    private let pendingKey = "persona.pending-activity.v1"
    private var flushing = false

    init(api: ProxyAPIClient, auth: AuthService) {
        self.api = api
        self.auth = auth
    }

    private var pending: [Pending] {
        get { (try? JSONDecoder().decode([Pending].self, from: UserDefaults.standard.data(forKey: pendingKey) ?? Data())) ?? [] }
        set { if let data = try? JSONEncoder().encode(newValue) { UserDefaults.standard.set(data, forKey: pendingKey) } }
    }

    func recordConversation(personaID: String, chatID: String, owner: String, rating: Int?) async {
        guard auth.currentUserId == owner else { return }
        let item = Pending(personaID: personaID, chatID: chatID, owner: owner, rating: rating)
        if !pending.contains(item) { pending.append(item) }
        await flushPending()
    }

    private func flushPending() async {
        guard !flushing, let owner = auth.currentUserId else { return }
        flushing = true
        defer { flushing = false }
        for item in pending where item.owner == owner {
            guard auth.currentUserId == owner else { return }
            do {
                try await api.put(path: "/v1/personas/\(item.personaID)/conversations/\(item.chatID)",
                                  body: PersonaActivityBody(rating: item.rating))
                pending.removeAll { $0 == item }
            } catch { continue }
        }
    }

    func list() async throws -> [Persona] {
        await flushPending()
        // The route may answer with a bare array or `{ "personas": [...] }`.
        if let envelope: PersonaListEnvelope = try? await api.get(path: "/v1/personas") {
            return envelope.personas
        }
        return try await api.get(path: "/v1/personas")
    }

    func setFavorite(id: String, isFavorite: Bool) async throws {
        let escaped = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let path = "/v1/personas/\(escaped)/favorite"
        if isFavorite {
            try await api.put(path: path, body: PersonaEmptyBody())
        } else {
            try await api.delete(path: path)
        }
    }
}

// MARK: - MockPersonaService

@MainActor
final class MockPersonaService: PersonaService {

    var personas: [Persona]
    var listError: Error?
    var favoriteError: Error?
    private(set) var favoriteCalls: [(id: String, isFavorite: Bool)] = []

    init(personas: [Persona] = PersonaFixtures.all) {
        self.personas = personas
    }

    func list() async throws -> [Persona] {
        if let listError { throw listError }
        return personas
    }

    func recordConversation(personaID: String, chatID: String, owner: String, rating: Int?) async {}

    func setFavorite(id: String, isFavorite: Bool) async throws {
        favoriteCalls.append((id, isFavorite))
        if let favoriteError { throw favoriteError }
    }
}
