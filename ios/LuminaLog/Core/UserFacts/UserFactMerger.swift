import Foundation

/// Pure: applies the server's ops to the facts. This is where the feature's promises
/// live: dates come from episodes, not the model; a user-authored fact is never
/// rewritten (update and invalidate become a proposal); a deleted fact never comes
/// back; nothing is deleted on contradiction, it is invalidated with an end date.
/// Spec: docs/superpowers/specs/2026-12-02-memory-facts-v2-crosslink-design.md.
enum UserFactMerger {

    struct Outcome: Equatable {
        /// Facts created or changed, to save.
        var upserts: [UserFact] = []
        var added = 0
        var confirmed = 0
        var updated = 0
        var invalidated = 0
        var proposed = 0
        var dropped = 0
    }

    static let maxEvidence = 20

    static func apply(
        _ ops: [UserFactOperation],
        to facts: [UserFact],
        batch: UserFactPlanner.Batch,
        model: String,
        now: Date,
        makeId: () -> String = { UUID().uuidString }
    ) -> Outcome {
        var byId = Dictionary(facts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var order: [String] = []
        var outcome = Outcome()
        var invalidatedNow: [String] = []
        var addedNow: [String] = []

        func touch(_ fact: UserFact) {
            byId[fact.id] = fact
            if !order.contains(fact.id) { order.append(fact.id) }
        }

        for op in ops {
            let evidence = op.evidence.filter { batch.entryDates[$0] != nil }
            let dates = evidence.compactMap { batch.entryDates[$0] }
            guard let earliest = dates.min(), let latest = dates.max() else { outcome.dropped += 1; continue }
            let newBeatLinks = resolveBeatLinks(op.beatIds, evidence: evidence, batch: batch)

            switch op.op {
            case "add":
                guard let category = op.category.flatMap(UserFactCategory.decodeMigrating),
                      let statement = clean(op.statement) else { outcome.dropped += 1; continue }
                if isTombstoned(category: category, statement: statement, in: byId.values) {
                    outcome.dropped += 1; continue
                }
                let key = normalized(statement)
                let same: (UserFact) -> Bool = { $0.category == category && normalized($0.statement) == key }
                if var twin = byId.values.first(where: { $0.status == .active && same($0) }) {
                    confirm(&twin, evidence: evidence, beatLinks: newBeatLinks, latest: latest, now: now)
                    touch(twin)
                    outcome.confirmed += 1
                    continue
                }
                let memoryKind = op.memoryKind.flatMap(UserFactMemoryKind.init(rawValue:)) ?? .semantic
                let importance = clampedImportance(op.importance) ?? 5
                let fact = UserFact(
                    id: makeId(), category: category, subject: clean(op.subject) ?? "", statement: statement,
                    status: .active, origin: .extracted, userAuthored: false,
                    evidence: appendingEvidence([], evidence),
                    firstObservedAt: earliest, lastConfirmedAt: latest,
                    validFrom: earliest, validTo: nil, supersededBy: nil, proposal: nil,
                    createdAt: now, updatedAt: now, model: model, promptVersion: UserFactPlanner.promptVersion,
                    memoryKind: memoryKind, importance: importance, beatLinks: newBeatLinks
                )
                touch(fact)
                addedNow.append(fact.id)
                outcome.added += 1

            case "confirm", "update", "invalidate":
                guard let ref = op.ref, let id = batch.refs[ref], var fact = byId[id], fact.status == .active else {
                    outcome.dropped += 1; continue
                }
                if op.op == "confirm" {
                    confirm(&fact, evidence: evidence, beatLinks: newBeatLinks, latest: latest, now: now)
                    outcome.confirmed += 1
                } else if op.op == "update" {
                    guard let statement = clean(op.statement) else { outcome.dropped += 1; continue }
                    if isTombstoned(category: fact.category, statement: statement, in: byId.values) {
                        outcome.dropped += 1; continue
                    }
                    if normalized(statement) == normalized(fact.statement) {
                        confirm(&fact, evidence: evidence, beatLinks: newBeatLinks, latest: latest, now: now)
                        outcome.confirmed += 1
                    } else if fact.userAuthored {
                        fact.proposal = UserFactProposal(kind: .update, statement: statement, validTo: nil,
                                                         reason: nil, evidence: evidence)
                        fact.beatLinks = appendingBeatLinks(fact.beatLinks, newBeatLinks)
                        fact.updatedAt = now
                        outcome.proposed += 1
                    } else {
                        fact.statement = statement
                        if let imp = clampedImportance(op.importance) { fact.importance = imp }
                        fact.model = model
                        fact.promptVersion = UserFactPlanner.promptVersion
                        confirm(&fact, evidence: evidence, beatLinks: newBeatLinks, latest: latest, now: now)
                        outcome.updated += 1
                    }
                } else {
                    let start = fact.validFrom ?? fact.firstObservedAt
                    let current = evidence.filter { batch.entryDates[$0].map { $0 >= start } ?? false }
                    guard let ended = current.compactMap({ batch.entryDates[$0] }).min() else {
                        outcome.dropped += 1; continue
                    }
                    if fact.userAuthored {
                        fact.proposal = UserFactProposal(kind: .invalidate, statement: nil, validTo: ended,
                                                         reason: clean(op.reason), evidence: current)
                        outcome.proposed += 1
                    } else {
                        fact.status = .invalidated
                        fact.validTo = ended
                        fact.evidence = appendingEvidence(fact.evidence, current)
                        invalidatedNow.append(fact.id)
                        outcome.invalidated += 1
                    }
                    fact.updatedAt = now
                }
                touch(fact)

            default:
                outcome.dropped += 1
            }
        }

        let singleValuedCategories: Set<UserFactCategory> = [.place, .work]
        for oldId in invalidatedNow {
            guard var old = byId[oldId] else { continue }
            let candidates = addedNow.compactMap { byId[$0] }.filter { $0.category == old.category }
            let match = candidates.first { normalized($0.subject) == normalized(old.subject) }
                ?? (singleValuedCategories.contains(old.category) && candidates.count == 1 ? candidates[0] : nil)
            if let match {
                old.supersededBy = match.id
                touch(old)
            }
        }

        outcome.upserts = order.compactMap { byId[$0] }
        return outcome
    }

    /// Removes evidence refs whose journal entry was deleted. Never touches chat refs.
    static func pruneDeletedEntries(
        _ facts: [UserFact], liveEntryIds: Set<String>, now: Date
    ) -> (updated: [UserFact], deletedIds: [String]) {
        pruneDeletedSources(facts, liveJournalIds: liveEntryIds, liveChatIds: nil, now: now)
    }

    /// Prunes journal refs only against a server-confirmed `liveJournalIds` set, and
    /// prunes call/chat/lifeStory refs only against a server-confirmed `liveChatIds` set.
    /// Passing nil for either set leaves refs of that kind untouched.
    static func pruneDeletedSources(
        _ facts: [UserFact],
        liveJournalIds: Set<String>?,
        liveChatIds: Set<String>?,
        now: Date
    ) -> (updated: [UserFact], deletedIds: [String]) {
        var updated: [UserFact] = []
        var deleted: [String] = []
        for var fact in facts {
            let kept = fact.evidence.filter { raw in
                let ref = EvidenceRef(encoded: raw)
                switch ref.kind {
                case .journal:
                    guard let liveJournalIds else { return true }
                    return liveJournalIds.contains(ref.id)
                case .voiceCall, .textChat, .lifeStory:
                    guard let liveChatIds else { return true }
                    return liveChatIds.contains(ref.id)
                }
            }
            let keptBeatLinks = liveJournalIds.map { live in
                fact.beatLinks.filter { live.contains($0.entryId) }
            } ?? fact.beatLinks
            guard kept.count != fact.evidence.count || keptBeatLinks.count != fact.beatLinks.count else { continue }
            if kept.isEmpty, !fact.userAuthored, fact.status != .rejected {
                deleted.append(fact.id)
                continue
            }
            fact.evidence = kept
            fact.beatLinks = keptBeatLinks
            fact.updatedAt = now
            updated.append(fact)
        }
        return (updated, deleted)
    }

    /// Appends new refs (deduplicated semantically by `EvidenceRef`, order kept) and keeps newest `maxEvidence`.
    static func appendingEvidence(_ existing: [String], _ new: [String]) -> [String] {
        var result = existing
        var seen = Set(existing.map(EvidenceRef.init(encoded:)))
        for id in new {
            let ref = EvidenceRef(encoded: id)
            if !seen.contains(ref) {
                seen.insert(ref)
                result.append(id)
            }
        }
        return Array(result.suffix(maxEvidence))
    }

    static func appendingBeatLinks(_ existing: [FactBeatLink], _ new: [FactBeatLink]) -> [FactBeatLink] {
        var result = existing
        for link in new {
            if !result.contains(where: { $0.entryId == link.entryId && $0.beatId == link.beatId }) {
                result.append(link)
            }
        }
        return result
    }

    /// Case- and diacritic-folded, punctuation to spaces, whitespace collapsed.
    static func normalized(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        let spaced = String(folded.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " })
        return spaced.split(separator: " ").joined(separator: " ")
    }

    private static func isTombstoned(
        category: UserFactCategory, statement: String, in facts: Dictionary<String, UserFact>.Values
    ) -> Bool {
        let key = normalized(statement)
        return facts.contains { $0.status == .rejected && $0.category == category && normalized($0.statement) == key }
    }

    private static func confirm(
        _ fact: inout UserFact,
        evidence: [String],
        beatLinks: [FactBeatLink],
        latest: Date,
        now: Date
    ) {
        fact.evidence = appendingEvidence(fact.evidence, evidence)
        fact.beatLinks = appendingBeatLinks(fact.beatLinks, beatLinks)
        fact.lastConfirmedAt = max(fact.lastConfirmedAt, latest)
        fact.updatedAt = now
    }

    private static func resolveBeatLinks(
        _ beatIds: [String]?,
        evidence: [String],
        batch: UserFactPlanner.Batch
    ) -> [FactBeatLink] {
        guard let beatIds, !beatIds.isEmpty else { return [] }
        var links: [FactBeatLink] = []
        for rawEvidence in evidence {
            let ref = EvidenceRef(encoded: rawEvidence)
            guard ref.kind == .journal, let map = batch.beatTextsByEpisode[rawEvidence] else { continue }
            for beatId in beatIds {
                if let beatText = map[beatId],
                   !links.contains(where: { $0.entryId == ref.id && $0.beatId == beatId }) {
                    links.append(FactBeatLink(entryId: ref.id, beatId: beatId, beatText: beatText))
                }
            }
        }
        return links
    }

    private static func clampedImportance(_ value: Int?) -> Int? {
        guard let value else { return nil }
        return max(3, min(10, value))
    }

    private static func clean(_ text: String?) -> String? {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}
