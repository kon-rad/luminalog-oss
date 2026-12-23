import Foundation

@MainActor
final class LeaderboardViewModel: ObservableObject {

    /// Which board is shown.
    enum Board: String, CaseIterable, Identifiable {
        case words
        case prompts

        var id: String { rawValue }
        var title: String {
            switch self {
            case .words: return "Words"
            case .prompts: return "Prompts"
            }
        }
    }

    enum LoadState: Equatable {
        case loading
        case loaded
        case failed(String)
    }

    @Published var selected: Board = .words
    @Published private(set) var state: LoadState = .loading
    @Published private(set) var words: [LeaderboardEntry] = []
    @Published private(set) var prompts: [LeaderboardEntry] = []

    let currentUserId: String?
    private let service: LeaderboardService

    init(service: LeaderboardService, currentUserId: String?) {
        self.service = service
        self.currentUserId = currentUserId
    }

    /// The rows for the currently-selected board.
    var entries: [LeaderboardEntry] {
        switch selected {
        case .words: return words
        case .prompts: return prompts
        }
    }

    func isCurrentUser(_ entry: LeaderboardEntry) -> Bool {
        guard let currentUserId else { return false }
        return entry.userId == currentUserId
    }

    func load() async {
        state = .loading
        do {
            let boards = try await service.fetch()
            words = boards.words
            prompts = boards.prompts
            state = .loaded
        } catch {
            state = .failed(error.localizedDescription)
        }
    }
}
