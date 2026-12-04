import XCTest
@testable import LuminaLog

final class UserFactsMemoryTests: XCTestCase {

    private typealias F = UserFactFixtures

    func testListsCurrentFactsUsersFirstThenMostRecent() {
        let now = F.date("2026-09-28T12:00:00Z")
        let block = UserFactsMemory.block(facts: [
            F.fact("a", category: .place, statement: "You live in Forest City.", lastConfirmed: "2026-09-20T10:00:00Z"),
            F.fact("b", category: .person, statement: "Maya is my sister.", userAuthored: true, lastConfirmed: "2026-01-01T10:00:00Z"),
            F.fact("c", category: .goal, statement: "You want to run a marathon.", lastConfirmed: "2026-09-25T10:00:00Z"),
            F.fact("old", statement: "Old.", status: .invalidated),
            F.fact("tomb", statement: "Deleted.", status: .rejected),
        ], now: now)
        XCTAssertEqual(block, """
        What they have told you about their life (current; they can edit this list):
        - Person: Maya is my sister.
        - Goal or plan: You want to run a marathon.
        - Place: You live in Forest City.
        """)
    }

    func testEffectiveImportanceElevatesHighImportanceAndCrossSourceAboveStaleLowEpisodic() {
        let now = F.date("2026-12-01T12:00:00Z")
        var staleEpisodic = F.fact("e", category: .event, statement: "Had coffee at a cafe.", lastConfirmed: "2026-03-01T10:00:00Z")
        staleEpisodic.memoryKind = .episodic
        staleEpisodic.importance = 3

        var crossSource = F.fact("x", category: .work, statement: "You are building Argo.", evidence: ["journal:e1", "call:c1", "lifeStory:ls1"], lastConfirmed: "2026-09-01T10:00:00Z")
        crossSource.memoryKind = .semantic
        crossSource.importance = 8

        var highCore = F.fact("core", category: .identity, statement: "Family comes first.", userAuthored: true, lastConfirmed: "2026-06-01T10:00:00Z")
        highCore.importance = 9

        let block = UserFactsMemory.block(facts: [staleEpisodic, crossSource, highCore], now: now) ?? ""
        let lines = block.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 4)
        XCTAssertTrue(lines[1].contains("Family comes first."))
        XCTAssertTrue(lines[2].contains("You are building Argo."))
        XCTAssertTrue(lines[3].contains("Had coffee at a cafe."))
    }

    func testOpeningUsesOnlyActiveHighImportanceFacts() {
        var low = F.fact("low", statement: "Low signal.")
        low.importance = 6
        var high = F.fact("high", statement: "A current priority.")
        high.importance = 7
        var retired = F.fact("retired", statement: "Old priority.", status: .invalidated)
        retired.importance = 10
        let block = UserFactsMemory.openingBlock(facts: [retired, low, high], limit: 3)
        XCTAssertTrue(block?.contains("A current priority.") == true)
        XCTAssertFalse(block?.contains("Low signal.") == true)
        XCTAssertFalse(block?.contains("Old priority.") == true)
    }

    func testCapsTheNumberOfLines() {
        let facts = (1...40).map { F.fact("f\($0)") }
        let lines = UserFactsMemory.block(facts: facts, limit: 30)?.split(separator: "\n") ?? []
        XCTAssertEqual(lines.count, 31)
    }

    func testNilWhenThereIsNothingCurrent() {
        XCTAssertNil(UserFactsMemory.block(facts: []))
        XCTAssertNil(UserFactsMemory.block(facts: [F.fact("x", status: .rejected)]))
    }
}
