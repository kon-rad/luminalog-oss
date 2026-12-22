import Foundation

/// The facts block at the top of the voice call's `memoryContext`: the most compact
/// memory Argo has, so it goes first (lost in the middle). Current facts only;
/// proposals are not applied, ended and deleted facts are left out.
/// Ranked by `effectiveImportance(now:)` so high-importance, reinforced, cross-source,
/// and user-authored memories rise above low-importance stale episodic items.
enum UserFactsMemory {

    static let defaultLimit = 30

    static func current(_ fact: UserFact, at now: Date) -> Bool {
        fact.status == .active && fact.supersededBy == nil &&
            (fact.validFrom ?? .distantPast) <= now && (fact.validTo ?? .distantFuture) > now &&
            !fact.statement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func portrait(_ facts: [UserFact], now: Date) -> [UserFact] {
        let sorted = facts.filter { current($0, at: now) }.sorted { a, b in
            if a.userAuthored != b.userAuthored { return a.userAuthored }
            if a.importance != b.importance { return a.importance > b.importance }
            if a.lastConfirmedAt != b.lastConfirmedAt { return a.lastConfirmedAt > b.lastConfirmedAt }
            return a.id < b.id
        }
        var seen = Set<String>()
        var counts: [UserFactCategory: Int] = [:]
        var remaining = 750
        return sorted.filter { fact in
            let words = fact.statement.split(whereSeparator: { $0.isWhitespace })
            guard words.count <= remaining, counts[fact.category, default: 0] < 5,
                  seen.insert(words.joined(separator: " ").lowercased()).inserted else { return false }
            remaining -= words.count
            counts[fact.category, default: 0] += 1
            return true
        }
    }

    // Keep one high-ranked statement per category before filling the remaining
    // space. Match the web client. 1600 UTF-8 bytes approximates 400 English tokens.
    static func aboutMe(_ facts: [UserFact], now: Date) -> [UserFact] {
        let ranked = portrait(facts, now: now)
        var seen = Set<UserFactCategory>()
        let first = ranked.filter { seen.insert($0.category).inserted }
        let ids = Set(first.map(\.id))
        var remaining = 1600
        return (first + ranked.filter { !ids.contains($0.id) }).filter { fact in
            let cost = fact.statement.utf8.count + 1
            guard cost <= remaining else { return false }
            remaining -= cost
            return true
        }
    }

    /// Only remove whole lines from the previous selection. Never add a prompt or truncate a claim.
    static func compact(_ candidates: [UserFact], facts: [UserFact], now: Date) -> [UserFact] {
        let ids = Set(portrait(facts, now: now).map(\.id))
        var remaining = 150
        return candidates.filter { fact in
            let cost = fact.statement.utf8.count + (remaining == 150 ? 0 : 1)
            guard ids.contains(fact.id), cost <= remaining else { return false }
            remaining -= cost
            return true
        }
    }

    static func openingFacts(_ facts: [UserFact], limit: Int, now: Date) -> [UserFact] {
        let ranked = facts.filter { $0.status == .active && $0.importance >= 7 }.sorted {
            let a = $0.effectiveImportance(now: now), b = $1.effectiveImportance(now: now)
            if a != b { return a > b }
            if $0.lastConfirmedAt != $1.lastConfirmedAt { return $0.lastConfirmedAt > $1.lastConfirmedAt }
            return $0.id < $1.id
        }
        return compact(Array(ranked.prefix(limit)), facts: facts, now: now)
    }

    /// The Memory screen marks scores of seven and above as high importance.
    static func openingBlock(facts: [UserFact], limit: Int) -> String? {
        let lines = openingFacts(facts, limit: limit, now: Date()).map(\.statement)
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// Put active memories about the current topic ahead of generally important
    /// ones. Supply the same fallback order for a question without a match.
    static func conversationBlock(facts: [UserFact], query: String, now: Date, requireMatch: Bool = false) -> String? {
        let terms = Set(EntryRetriever.tokenize(query))
        let matches = facts.filter { $0.status == .active }.map { fact in
            (fact, terms.intersection(EntryRetriever.tokenize(fact.subject + " " + fact.statement)).count)
        }.filter { !requireMatch || $0.1 > 0 }.sorted { left, right in
            if left.1 != right.1 { return left.1 > right.1 }
            let a = left.0.effectiveImportance(now: now), b = right.0.effectiveImportance(now: now)
            if a != b { return a > b }
            return left.0.lastConfirmedAt > right.0.lastConfirmedAt
        }
        let top = matches.prefix(3)
        let related = top.filter { $0.1 > 0 && current($0.0, at: now) }.map { $0.0 }
        let fallback = top.filter { $0.1 == 0 }.map { $0.0 }
        let selected = related + compact(fallback, facts: facts, now: now)
        return selected.isEmpty ? nil : selected.map(\.statement).joined(separator: "\n")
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
