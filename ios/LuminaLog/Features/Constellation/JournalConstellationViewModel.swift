import Foundation

@MainActor
final class JournalConstellationViewModel: ObservableObject {

    enum State: Equatable {
        case idle
        case loading
        case loaded(JournalGraph)
        case empty
        case failed
    }

    @Published private(set) var state: State = .idle

    var graph: JournalGraph? {
        if case .loaded(let graph) = state { return graph }
        return nil
    }

    private let ai: AIService

    init(ai: AIService) {
        self.ai = ai
    }

    func load() async {
        state = .loading
        do {
            let graph = try await ai.journalGraph()
            state = graph.nodes.isEmpty ? (graph.incomplete == true ? .failed : .empty) : .loaded(graph)
        } catch {
            state = .failed
        }
    }

    func retry() async {
        await load()
    }
}
