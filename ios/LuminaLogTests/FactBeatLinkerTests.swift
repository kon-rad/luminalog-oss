import XCTest
@testable import LuminaLog

final class FactBeatLinkerTests: XCTestCase {

    private typealias F = UserFactFixtures

    private func beat(
        id: String = "b0",
        text: String = "Decided to move back to Tokyo",
        quote: String = "I decided to move back to Tokyo this autumn.",
        mentions: [Mention] = [Mention(surface: "Tokyo", type: .place)]
    ) -> Beat {
        Beat(
            id: id, tier: .map, kind: .event, text: text, quote: quote, quoteStart: 0,
            domain: .place, isSpine: true, isKeeper: true, generality: 0.5, keepScore: 0.8,
            degree: 1, mentions: mentions
        )
    }

    func testMatchesExplicitBeatLink() {
        var fact = F.fact("f1", category: .place, subject: "Japan", statement: "You plan to relocate.", evidence: ["journal:e1"])
        fact.beatLinks = [FactBeatLink(entryId: "e1", beatId: "b0", beatText: "Decided to move back to Tokyo")]
        let targetBeat = beat(id: "b0", text: "Something else", quote: "Other words", mentions: [])
        XCTAssertEqual(FactBeatLinker.linkedFacts(for: targetBeat, in: "e1", from: [fact]).map(\.id), ["f1"])
    }

    func testMatchesBySubjectToMentionFallback() {
        let fact = F.fact("f1", category: .place, subject: "Tokyo", statement: "You love living there.", evidence: ["e1"])
        let targetBeat = beat(id: "b1", text: "Walked around Shibuya", quote: "Quiet evening walk.", mentions: [Mention(surface: "Tokyo", type: .place)])
        XCTAssertEqual(FactBeatLinker.linkedFacts(for: targetBeat, in: "e1", from: [fact]).map(\.id), ["f1"])
    }

    func testDoesNotMatchUnrelatedEntry() {
        let fact = F.fact("f1", category: .place, subject: "Tokyo", statement: "You decided to move back to Tokyo.", evidence: ["journal:e2"])
        let targetBeat = beat(id: "b0")
        XCTAssertTrue(FactBeatLinker.linkedFacts(for: targetBeat, in: "e1", from: [fact]).isEmpty)
    }

    func testLinkFactsPopulatesBeatLinksWhenMapArrivesLater() {
        let fact = F.fact("f1", category: .place, subject: "Tokyo", statement: "You decided to move back to Tokyo.", evidence: ["journal:e1"])
        var entry = F.entry("e1", "2026-09-21T10:00:00Z", content: "I decided to move back to Tokyo this autumn.")
        entry.cognitiveMap = CognitiveMapGeneration(
            map: CognitiveMap(v: 1, beats: [beat(id: "b0")], edges: [])
        )
        let now = F.date("2026-09-22T10:00:00Z")
        let updated = FactBeatLinker.linkFacts([fact], to: entry, now: now)
        XCTAssertEqual(updated.count, 1)
        XCTAssertEqual(updated[0].beatLinks, [FactBeatLink(entryId: "e1", beatId: "b0", beatText: "Decided to move back to Tokyo")])
        // Idempotent second run produces no further updates.
        XCTAssertTrue(FactBeatLinker.linkFacts(updated, to: entry, now: now).isEmpty)
    }

    func testPruneDeletedSourcesSeparatesJournalsFromChats() {
        let now = F.date("2026-09-28T12:00:00Z")
        let journalFact = F.fact("j1", evidence: ["journal:e1"])
        let chatFact = F.fact("c1", evidence: ["call:chat1"])
        let mixedFact = F.fact("m1", evidence: ["journal:e_gone", "lifeStory:ls1"])

        let (updated, deleted) = UserFactMerger.pruneDeletedSources(
            [journalFact, chatFact, mixedFact],
            liveJournalIds: ["e1"],
            liveChatIds: nil,
            now: now
        )
        XCTAssertTrue(deleted.isEmpty, "chatFact must not be deleted when only journal ids are pruned")
        XCTAssertEqual(updated.map(\.id), ["m1"])
        XCTAssertEqual(updated[0].evidence, ["lifeStory:ls1"])

        let (updated2, deleted2) = UserFactMerger.pruneDeletedSources(
            [journalFact, chatFact],
            liveJournalIds: nil,
            liveChatIds: ["other-chat"],
            now: now
        )
        XCTAssertTrue(updated2.isEmpty)
        XCTAssertEqual(deleted2, ["c1"], "deleting chat must not affect journalFact")
    }
}
