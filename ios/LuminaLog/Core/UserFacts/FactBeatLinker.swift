import Foundation

/// Pure deterministic bi-directional linker between `UserFact`s and per-entry
/// `CognitiveMap` beats. Zero LLM calls.
/// Spec: docs/superpowers/specs/2026-12-02-memory-facts-v2-crosslink-design.md.
enum FactBeatLinker {

    private static let stopWords: Set<String> = [
        "the", "and", "for", "that", "this", "with", "from", "your", "you", "are", "was",
        "were", "have", "has", "had", "not", "but", "about", "into", "over", "after",
        "before", "when", "where", "what", "who", "how", "why", "will", "would", "could",
        "should", "been", "being", "their", "them", "they", "there", "then", "than", "very",
        "just", "more", "most", "some", "also", "still", "only", "really", "felt", "feel",
    ]

    /// Returns active facts that match `beat` in `entryId`, ordered by effective importance.
    static func linkedFacts(
        for beat: Beat,
        in entryId: String,
        from facts: [UserFact],
        now: Date = Date()
    ) -> [UserFact] {
        facts
            .filter { $0.status == .active && matches(fact: $0, beat: beat, entryId: entryId) }
            .sorted { lhs, rhs in
                let li = lhs.effectiveImportance(now: now)
                let ri = rhs.effectiveImportance(now: now)
                if li != ri { return li > ri }
                return lhs.lastConfirmedAt > rhs.lastConfirmedAt
            }
    }

    /// Returns drawn beats in `entry`'s CognitiveMap that match `fact`.
    static func matchingBeats(for fact: UserFact, in entry: JournalEntry) -> [Beat] {
        guard let map = entry.cognitiveMap?.map else { return [] }
        return map.drawnBeats.filter { matches(fact: fact, beat: $0, entryId: entry.id) }
    }

    /// Populates `beatLinks` on facts citing `entry` when a CognitiveMap arrives after
    /// fact extraction. Returns only the facts that actually gained new links.
    static func linkFacts(_ facts: [UserFact], to entry: JournalEntry, now: Date) -> [UserFact] {
        guard let map = entry.cognitiveMap?.map, !map.drawnBeats.isEmpty else { return [] }
        var updated: [UserFact] = []
        for var fact in facts where fact.status == .active && fact.citesJournal(entryId: entry.id) {
            let matched = map.drawnBeats.filter { matches(fact: fact, beat: $0, entryId: entry.id) }
            guard !matched.isEmpty else { continue }
            var changed = false
            for beat in matched {
                if !fact.beatLinks.contains(where: { $0.entryId == entry.id && $0.beatId == beat.id }) {
                    fact.beatLinks.append(FactBeatLink(entryId: entry.id, beatId: beat.id, beatText: beat.text))
                    changed = true
                }
            }
            if changed {
                fact.updatedAt = now
                updated.append(fact)
            }
        }
        return updated
    }

    /// True if `fact` explicitly links to `(entryId, beat.id)` OR cites `entryId` and
    /// matches `beat` by entity mention or lexical overlap.
    static func matches(fact: UserFact, beat: Beat, entryId: String) -> Bool {
        if fact.beatLinks.contains(where: { $0.entryId == entryId && $0.beatId == beat.id }) {
            return true
        }
        guard fact.citesJournal(entryId: entryId) else { return false }

        let subject = UserFactMerger.normalized(fact.subject)
        if !subject.isEmpty {
            let subjectTokens = contentTokens(subject)
            for mention in beat.mentions {
                let surface = UserFactMerger.normalized(mention.surface)
                guard !surface.isEmpty else { continue }
                if surface == subject || surface.contains(subject) || subject.contains(surface) {
                    return true
                }
                if !subjectTokens.isEmpty && !subjectTokens.isDisjoint(with: contentTokens(surface)) {
                    return true
                }
            }
        }

        let factTokens = contentTokens(fact.statement + " " + fact.subject)
        let beatTokens = contentTokens(beat.text + " " + beat.quote)
        return factTokens.intersection(beatTokens).count >= 2
    }

    static func contentTokens(_ text: String) -> Set<String> {
        let normalized = UserFactMerger.normalized(text)
        let words = normalized.split(separator: " ").map(String.init)
        return Set(words.filter { $0.count >= 3 && !stopWords.contains($0) })
    }
}
