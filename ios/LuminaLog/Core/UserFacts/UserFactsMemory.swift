import Foundation

/// The facts block at the top of the voice call's `memoryContext`: the most compact
/// memory Argo has, so it goes first (lost in the middle). Current facts only;
/// proposals are not applied, ended and deleted facts are left out.
/// Ranked by `effectiveImportance(now:)` so high-importance, reinforced, cross-source,
/// and user-authored memories rise above low-importance stale episodic items.
enum UserFactsMemory {

    static let defaultLimit = 30

    /// The Memory screen marks scores of seven and above as high importance.
    static func openingBlock(facts: [UserFact], limit: Int) -> String? {
        block(facts: facts.filter { $0.importance >= 7 }, limit: limit)
    }

    static func block(facts: [UserFact], limit: Int = defaultLimit, now: Date = Date()) -> String? {
        let current = facts
            .filter { $0.status == .active }
            .sorted { a, b in
                let ai = a.effectiveImportance(now: now)
                let bi = b.effectiveImportance(now: now)
                if ai != bi { return ai > bi }
                return a.lastConfirmedAt > b.lastConfirmedAt
            }
            .prefix(limit)
        guard !current.isEmpty else { return nil }
        let lines = current.map { "- \($0.category.singular): \($0.statement)" }
        return (["What they have told you about their life (current; they can edit this list):"] + lines)
            .joined(separator: "\n")
    }
}
