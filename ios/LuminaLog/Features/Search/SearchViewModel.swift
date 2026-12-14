import Foundation
import OSLog

@MainActor
final class SearchViewModel: ObservableObject {

    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "search")

    // MARK: - Types

    /// Why search cannot show results right now.
    enum Restriction: Equatable {
        case consent
        case plan
        case access
    }

    enum State: Equatable {
        case idle
        case loading
        /// Ranked entries. `mayBeIncomplete` is true while the index is still being built.
        case results([SearchResult], mayBeIncomplete: Bool)
        /// The search ran and nothing matched.
        case empty(mayBeIncomplete: Bool)
        /// Offline, a network error, or the search service failed. Retry is offered.
        case unavailable
        /// Consent is off or the plan does not include search.
        case restricted(Restriction)
    }

    // MARK: - Published state

    @Published var query = "" {
        didSet {
            // Results belong to the query that produced them. Editing the text
            // retires them and any request still in flight.
            guard query.trimmingCharacters(in: .whitespacesAndNewlines) != submittedQuery else { return }
            invalidate()
        }
    }
    @Published private(set) var state: State = .idle
    /// Entry type shown. Nil means every type.
    @Published var typeFilter: JournalType?

    // MARK: - Private

    private let ai: AIService
    /// Bumped for every search and every reset; a response is applied only if
    /// it still matches.
    private var generation = 0
    private var submittedQuery: String?
    private var resultsOwner: String?

    init(ai: AIService) {
        self.ai = ai
    }

    /// Types present in the current results, in the app's usual order.
    var availableTypes: [JournalType] {
        guard case .results(let results, _) = state else { return [] }
        let present = Set(results.map(\.type))
        return JournalType.allCases.filter { present.contains($0) }
    }

    var canSearch: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The results after the type filter. The ranking is unchanged.
    var visibleResults: [SearchResult] {
        guard case .results(let results, _) = state else { return [] }
        guard let typeFilter else { return results }
        return results.filter { $0.type == typeFilter }
    }

    // MARK: - Search

    func search() async {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }

        generation += 1
        let token = generation
        let owner = ai.signedInAccountID
        submittedQuery = q
        resultsOwner = owner
        typeFilter = nil
        state = .loading

        let next: State
        do {
            let outcome = try await ai.searchJournal(query: q)
            let partial = !outcome.indexComplete
            next = outcome.results.isEmpty
                ? .empty(mayBeIncomplete: partial)
                : .results(outcome.results, mayBeIncomplete: partial)
        } catch let error as JournalSearchError {
            switch error {
            case .consentRequired: next = .restricted(.consent)
            case .planRequired: next = .restricted(.plan)
            case .restricted: next = .restricted(.access)
            case .unavailable: next = .unavailable
            case .accountChanged:
                if token == generation { invalidate() }
                return
            }
        } catch is CancellationError {
            if token == generation { invalidate() }
            return
        } catch {
            Self.logger.error("search failed: \(error.localizedDescription, privacy: .public)")
            next = .unavailable
        }

        // A newer search or an edit superseded this one.
        guard token == generation else { return }
        // The account changed while the request was in flight: its results are
        // not this account's to see.
        guard ai.signedInAccountID == owner else {
            invalidate()
            return
        }
        state = next
    }

    /// Drop shown results if they were produced for a different account.
    func discardResultsIfAccountChanged() {
        guard submittedQuery != nil, ai.signedInAccountID != resultsOwner else { return }
        invalidate()
    }

    private func invalidate() {
        generation += 1
        submittedQuery = nil
        resultsOwner = nil
        typeFilter = nil
        if state != .idle { state = .idle }
    }
}
