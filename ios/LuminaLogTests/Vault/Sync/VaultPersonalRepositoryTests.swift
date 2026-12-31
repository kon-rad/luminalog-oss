import XCTest
import FirebaseFirestore
@testable import LuminaLog

/// A date with whole milliseconds, so every store returns it unchanged.
/// A date at a whole millisecond, built the way a stored timestamp reads back, so equality is exact.
private func at(_ ms: Int) -> Date {
    Timestamp(seconds: Int64(ms / 1000), nanoseconds: Int32(ms % 1000) * 1_000_000).dateValue()
}

private func first<T>(_ stream: AsyncStream<T>) async -> T? {
    for await value in stream { return value }
    return nil
}

/// 2026-12-01 12:00 UTC.
private let base = 1_796_126_400_000

private func report(_ id: String, date: String, findings: String) -> DailyInsightsReport {
    DailyInsightsReport(
        id: id, date: date, findings: findings, gem: "What would rest look like?", emotionSummary: "Calm, then curious.",
        totalWords: 1200, wordsToday: 340, streakCount: 4,
        emotions: [EmotionScore.Pick(name: "calm", score: 0.75), EmotionScore.Pick(name: "curious", score: 0.5)],
        imageUrl: URL(string: "https://example.org/a.jpg"), imageThumbUrl: nil, imageQuery: "harbour at dawn",
        photographerName: "A. Example", photographerUrl: nil, sourceEntryIds: ["e1", "e2"], model: "demo-model",
        generatedAt: at(base + 5))
}

private func fact(_ id: String, statement: String, status: UserFactStatus = .active, createdAt ms: Int = base) -> UserFact {
    UserFact(
        id: id, category: .person, subject: "Maya", statement: statement, status: status, origin: .extracted,
        userAuthored: false, evidence: ["journal:e1"], firstObservedAt: at(ms), lastConfirmedAt: at(ms + 10),
        validFrom: nil, validTo: nil, supersededBy: nil,
        proposal: UserFactProposal(kind: .update, statement: "Maya moved.", validTo: nil, reason: "newer entry", evidence: ["journal:e2"]),
        createdAt: at(ms), updatedAt: at(ms + 20), model: "demo-model", promptVersion: 3, memoryKind: .semantic, importance: 7,
        beatLinks: [])
}

/// The existing mocks and the vault repositories are asked for the same
/// behaviour: once reading through changes that are only staged on the device,
/// and once after every change was committed.
@MainActor
final class VaultPersonalRepositoryConformanceTests: XCTestCase {

    private struct Subject {
        let name: String
        let reports: DailyReportRepository
        let encouragements: EncouragementRepository
        let facts: UserFactRepository
        let settle: () async -> Void
        let keep: [Any]
    }

    private func subjects() async throws -> [Subject] {
        var out = [Subject(
            name: "mock", reports: MockDailyReportRepository(), encouragements: InMemoryEncouragementRepository(),
            facts: InMemoryUserFactRepository(), settle: {}, keep: [])]
        for committed in [false, true] {
            let h = try await VaultSyncHarness(uid: MockData.userId)
            let device = try await h.device("a")
            let session = await h.session(device)
            let index = VaultIdIndex(session: session, type: "report")
            out.append(Subject(
                name: committed ? "vault, committed" : "vault, staged only",
                reports: VaultDailyReportRepository(session: session, index: index),
                encouragements: VaultEncouragementRepository(session: session, index: index),
                facts: VaultUserFactRepository(session: session),
                settle: {
                    guard committed else { return }
                    let status = await device.engine.drain()
                    XCTAssertEqual(status.phase, .idle)
                },
                keep: [h, session]))
        }
        return out
    }

    func testDailyReports() async throws {
        for s in try await subjects() {
            let one = report("2026-12-01_1764547200000", date: "2026-12-01", findings: "First of the day")
            let two = report("2026-12-01_1764550800000", date: "2026-12-01", findings: "Second of the day")
            let three = report("2026-12-02_1764633600000", date: "2026-12-02", findings: "Next day")
            for item in [one, two, three] {
                try await s.reports.save(item)
                await s.settle()
            }
            let latest = try await s.reports.report(for: "2026-12-01")
            XCTAssertEqual(latest, two, s.name)
            let missing = try await s.reports.report(for: "2026-11-30")
            XCTAssertNil(missing, s.name)

            let page = try await s.reports.recentReports(limit: 2, after: nil)
            XCTAssertEqual(page, [three, two], s.name)
            let rest = try await s.reports.recentReports(limit: 2, after: page.last?.id)
            XCTAssertEqual(rest, [one], s.name)

            try await s.reports.deleteReport(id: two.id)
            await s.settle()
            let after = try await s.reports.recentReports(limit: 10, after: nil)
            XCTAssertEqual(after, [three, one], s.name)
            let fallback = try await s.reports.report(for: "2026-12-01")
            XCTAssertEqual(fallback, one, s.name)
        }
    }

    func testEncouragements() async throws {
        for s in try await subjects() {
            func message(_ day: String, _ slot: TimeOfDay, _ ms: Int) -> EncouragementMessage {
                EncouragementMessage(
                    id: EncouragementIds.documentId(dateKey: day, timeOfDay: slot), timeOfDay: slot,
                    text: "\(day) \(slot.rawValue)", createdAt: at(ms), deliveredAt: nil)
            }
            let dayOne = [message("2026-12-01", .morning, base), message("2026-12-01", .evening, base)]
            let dayTwo = [message("2026-12-02", .morning, base + 100), message("2026-12-02", .afternoon, base + 100)]
            let inputs = MirrorInputs(
                dateKey: "2026-12-01",
                sources: [MirrorSource(id: "e1", type: "text", title: "Harbour", createdAt: at(base - 50), content: "Fog.")],
                system: "system text", user: "user text", model: "demo-model", attempts: 2, fallbackSlots: [.evening],
                createdAt: at(base))

            let before = try await s.encouragements.hasBatch(forDateKey: "2026-12-01")
            XCTAssertFalse(before, s.name)
            try await s.encouragements.save(dayOne, inputs: inputs)
            await s.settle()
            try await s.encouragements.save(dayTwo, inputs: nil)
            await s.settle()

            let has = try await s.encouragements.hasBatch(forDateKey: "2026-12-01")
            XCTAssertTrue(has, s.name)
            let other = try await s.encouragements.hasBatch(forDateKey: "2026-12-03")
            XCTAssertFalse(other, s.name)
            let one = try await s.encouragements.message(id: dayOne[1].id)
            XCTAssertEqual(one, dayOne[1], s.name)
            let none = try await s.encouragements.message(id: "2026-12-09_morning")
            XCTAssertNil(none, s.name)
            let storedInputs = try await s.encouragements.inputs(forDateKey: "2026-12-01")
            XCTAssertEqual(storedInputs, inputs, s.name)
            let noInputs = try await s.encouragements.inputs(forDateKey: "2026-12-02")
            XCTAssertNil(noInputs, s.name)
            let ofDay = try await s.encouragements.messages(forDateKey: "2026-12-02")
            XCTAssertEqual(Set(ofDay.map(\.id)), Set(dayTwo.map(\.id)), s.name)

            // Three are delivered, one of them in the future (scheduled for a later slot).
            try await s.encouragements.markDelivered(id: dayOne[0].id, at: at(base + 1000))
            await s.settle()
            try await s.encouragements.markDelivered(id: dayOne[1].id, at: at(base + 2000))
            await s.settle()
            try await s.encouragements.markDelivered(id: dayTwo[0].id, at: at(base + 3000))
            await s.settle()
            try await s.encouragements.markDelivered(id: dayTwo[1].id, at: at(base + 90_000_000))
            await s.settle()

            let now = at(base + 4000)
            let page = try await s.encouragements.recentDelivered(limit: 2, before: now, after: nil)
            XCTAssertEqual(page.map(\.id), [dayTwo[0].id, dayOne[1].id], s.name)
            XCTAssertEqual(page.first?.deliveredAt, at(base + 3000), s.name)
            let rest = try await s.encouragements.recentDelivered(limit: 2, before: now, after: page.last?.deliveredAt)
            XCTAssertEqual(rest.map(\.id), [dayOne[0].id], s.name)
        }
    }

    func testUserFacts() async throws {
        for s in try await subjects() {
            let empty = try await s.facts.all()
            XCTAssertTrue(empty.isEmpty, s.name)
            let defaults = try await s.facts.state()
            XCTAssertEqual(defaults, UserFactExtractionState(), s.name)

            let a = fact("fact-a", statement: "Maya is your younger sister.", createdAt: base)
            var b = fact("fact-b", statement: "You row on Sundays.", status: .rejected, createdAt: base + 1000)
            b.proposal = nil
            b.validTo = at(base + 5000)
            b.supersededBy = "fact-a"
            for item in [a, b] {
                try await s.facts.save(item)
                await s.settle()
            }
            let both = try await s.facts.all()
            XCTAssertEqual(both, [a, b], s.name)

            var edited = a
            edited.statement = "Maya is your sister."
            edited.userAuthored = true
            edited.proposal = nil
            try await s.facts.save(edited)
            await s.settle()
            let afterEdit = try await s.facts.all()
            XCTAssertEqual(afterEdit, [edited, b], s.name)

            try await s.facts.delete(id: b.id)
            await s.settle()
            let afterDelete = try await s.facts.all()
            XCTAssertEqual(afterDelete, [edited], s.name)

            var state = UserFactExtractionState(
                processed: ["e1": 1_765_800_000_123], failures: ["e2": 2], skipped: ["e3": 1_765_800_000_456],
                learning: false, promptVersion: 3)
            try await s.facts.saveState(state)
            await s.settle()
            let saved = try await s.facts.state()
            XCTAssertEqual(saved, state, s.name)

            // Progress never touches `learning`, and a removed key really goes.
            var progress = UserFactExtractionState(processed: ["e9": 7], failures: [:], skipped: [:], learning: true, promptVersion: 4)
            try await s.facts.saveExtractionProgress(progress)
            await s.settle()
            progress.learning = false
            let merged = try await s.facts.state()
            XCTAssertEqual(merged, progress, s.name)
            state = merged

            try await s.facts.deleteAll()
            await s.settle()
            let none = try await s.facts.all()
            XCTAssertTrue(none.isEmpty, s.name)
            let kept = try await s.facts.state()
            XCTAssertEqual(kept, state, s.name)
        }
    }
}

/// What the vault repositories store, and what they read to do it.
@MainActor
final class VaultPersonalRepositoryTests: XCTestCase {

    private func open(_ h: VaultSyncHarness, _ record: VaultRecord, _ field: String) throws -> String {
        try h.open(VaultSealedField(json: record.json["fields"]?[field]))
    }

    func testRecordsHaveTheIdsFieldsAndContextStringsTheMigratorWrites() async throws {
        let h = try await VaultSyncHarness(uid: MockData.userId)
        let device = try await h.device("a")
        let session = await h.session(device)
        let index = VaultIdIndex(session: session, type: "report")
        let cipher = h.key.fieldCipher

        try await VaultDailyReportRepository(session: session, index: index)
            .save(report("2026-12-01_1764547200000", date: "2026-12-01", findings: "Found"))
        let message = EncouragementMessage(
            id: "2026-12-01_morning", timeOfDay: .morning, text: "Begin gently.", createdAt: at(base), deliveredAt: at(base + 7))
        let inputs = MirrorInputs(
            dateKey: "2026-12-01", sources: [], system: "s", user: nil, model: "m", attempts: 1, fallbackSlots: [],
            createdAt: at(base + 1), carousel: MirrorCarousel(theme: "pause", story: "Private", photo: nil))
        try await VaultEncouragementRepository(session: session, index: index).save([message], inputs: inputs)
        let facts = VaultUserFactRepository(session: session)
        try await facts.save(fact("fact-a", statement: "Maya is your younger sister."))
        try await facts.saveState(UserFactExtractionState(processed: ["e1": 5], learning: false, promptVersion: 2))
        let drained = await device.engine.drain()
        XCTAssertEqual(drained.phase, .idle)

        let vault = try await h.vault()
        let records = Dictionary(uniqueKeysWithValues: vault.state.liveRecords.map { ($0.id, $0) })

        let daily = try XCTUnwrap(records["report:daily:2026-12-01_1764547200000"])
        XCTAssertEqual(daily.type, "report")
        XCTAssertEqual(daily.json["kind"]?.stringValue, "daily")
        XCTAssertEqual(daily.json["createdAtMs"]?.safeInt, base + 5)
        XCTAssertEqual(VaultSealedField(json: daily.json["fields"]?["question"])?.aad, "dailyReports.question")
        XCTAssertEqual(try open(h, daily, "findings"), "Found")
        XCTAssertEqual(daily.json["meta"]?["generatedAtMs"]?.safeInt, base + 5)
        XCTAssertEqual(daily.json["meta"]?["date"]?.stringValue, "2026-12-01")
        XCTAssertNil(daily.json["meta"]?["findings"])

        let encouragement = try XCTUnwrap(records["report:encouragement:2026-12-01_morning"])
        XCTAssertEqual(encouragement.json["kind"]?.stringValue, "encouragement")
        XCTAssertEqual(VaultSealedField(json: encouragement.json["fields"]?["text"])?.aad, "dailyEncouragements.text")
        XCTAssertEqual(encouragement.json["meta"]?["timeOfDay"]?.stringValue, "morning")
        XCTAssertEqual(encouragement.json["meta"]?["deliveredAtMs"]?.safeInt, base + 7)
        XCTAssertEqual(encouragement.json["updatedAtMs"]?.safeInt, base + 7)

        let mirror = try XCTUnwrap(records["report:mirror-inputs:2026-12-01"])
        XCTAssertEqual(mirror.json["kind"]?.stringValue, "mirror-inputs")
        XCTAssertEqual(VaultSealedField(json: mirror.json["fields"]?["sources"])?.aad, "dailyEncouragementInputs.sources")
        XCTAssertEqual(VaultSealedField(json: mirror.json["fields"]?["carousel"])?.aad, "dailyEncouragementInputs.carousel")
        XCTAssertNil(mirror.json["fields"]?["user"])

        let memory = try XCTUnwrap(records["fact-a"])
        XCTAssertEqual(memory.type, "memory")
        XCTAssertEqual(memory.json["meta"]?["status"]?.stringValue, "active")
        XCTAssertEqual(memory.json["meta"]?["origin"]?.stringValue, "extracted")
        XCTAssertEqual(memory.json["meta"]?["userAuthored"]?.boolValue, false)
        XCTAssertEqual(memory.json["meta"]?["firstObservedAtMs"]?.safeInt, base)
        XCTAssertEqual(memory.json["createdAtMs"]?.safeInt, base)
        XCTAssertEqual(memory.json["updatedAtMs"]?.safeInt, base + 20)
        XCTAssertEqual(VaultSealedField(json: memory.json["fields"]?["statement"])?.aad, "userFacts.statement")
        XCTAssertEqual(VaultSealedField(json: memory.json["fields"]?["meta"])?.aad, "userFacts.meta")
        XCTAssertEqual(try cipher.decrypt(try XCTUnwrap(VaultSealedField(json: memory.json["fields"]?["category"])).envelope,
                                          context: "userFacts.category"), "person")

        let state = try XCTUnwrap(records["state:extraction"])
        XCTAssertEqual(state.type, "state")
        XCTAssertEqual(state.json["meta"]?["learning"]?.boolValue, false)
        XCTAssertEqual(state.json["meta"]?["processed"]?["e1"]?.safeInt, 5)
        XCTAssertEqual(state.json["fields"]?.objectValue?.count, 0)
    }

    /// A memory as the migrator copies it from `userFacts/{uid}/facts/{id}`: status `active`.
    func testReadsAMemoryTheMigratorWrote() async throws {
        let h = try await VaultSyncHarness(uid: MockData.userId)
        let device = try await h.device("a")
        let session = await h.session(device)
        let meta = VaultJSONObject([
            ("createdAtMs", .int(base)), ("evidence", ["journal:e1"]), ("firstObservedAtMs", .int(base)),
            ("lastConfirmedAtMs", .int(base)), ("model", "demo-model"), ("origin", "extracted"), ("promptVersion", 3),
            ("status", "active"), ("updatedAtMs", .int(base)), ("userAuthored", true),
        ])
        let draft = VaultRecordDraft.generic(
            type: "memory", id: "fact-m", createdAtMs: base, updatedAtMs: base,
            fields: [
                ("category", try h.seal("person", "userFacts.category")), ("subject", try h.seal("Maya", "userFacts.subject")),
                ("statement", try h.seal("Maya is your sister.", "userFacts.statement")),
            ], meta: meta)
        try await session.stage([VaultDocumentMapping.replace(draft)])
        _ = await device.engine.drain()

        let facts = try await VaultUserFactRepository(session: session).all()
        XCTAssertEqual(facts.map(\.id), ["fact-m"])
        XCTAssertEqual(facts.first?.status, .active)
        XCTAssertEqual(facts.first?.statement, "Maya is your sister.")
        XCTAssertEqual(facts.first?.importance, 8)
        XCTAssertEqual(facts.first?.createdAt, at(base))
    }

    func testMemoryBatchStagesProgressAndAllFactsTogether() async throws {
        let h = try await VaultSyncHarness(uid: MockData.userId)
        let device = try await h.device("batch")
        let session = await h.session(device)
        let repo = VaultUserFactRepository(session: session)
        let state = UserFactExtractionState()
        try await repo.saveBatch([fact("a", statement: "A"), fact("b", statement: "B")], progress: state)
        try await repo.saveExtractionProgress(state)
        let operations = await device.engine.pendingOperations()
        XCTAssertEqual(operations.count, 1)
        XCTAssertEqual(operations.first?.mutations.count, 3)
        let status = await device.engine.drain()
        XCTAssertEqual(status.pending, 0)
        XCTAssertEqual(h.catalog.commitCalls, 1)
    }

    func testRepeatedDeliveryDoesNotQueueDuplicateChanges() async throws {
        let h = try await VaultSyncHarness(uid: MockData.userId)
        let device = try await h.device("a")
        let session = await h.session(device)
        let repository = VaultEncouragementRepository(session: session, index: VaultIdIndex(session: session, type: "report"))
        let id = "2026-12-01_morning"
        try await repository.save([EncouragementMessage(id: id, timeOfDay: .morning, text: "Begin.", createdAt: at(base), deliveredAt: nil)], inputs: nil)
        try await repository.markDelivered(id: id, at: at(base + 1000))
        let before = await device.engine.pendingOperations().count
        for _ in 0..<20 { try await repository.markDelivered(id: id, at: at(base + 1000)) }
        let after = await device.engine.pendingOperations().count
        XCTAssertEqual(after, before)
        _ = await device.engine.drain()
        try await repository.markDelivered(id: id, at: at(base + 1000))
        let pending = await device.engine.pendingOperations().count
        XCTAssertEqual(pending, 0)
        let time = at(base + 2000)
        let attempts = (0..<20).map { _ in Task { @MainActor in try await repository.markDelivered(id: id, at: time) } }
        for attempt in attempts { try await attempt.value }
        let changed = await device.engine.pendingOperations().count
        XCTAssertEqual(changed, 1)
    }

    func testWhatEachPathReads() async throws {
        let h = try await VaultSyncHarness(uid: MockData.userId)
        let device = try await h.device("a")
        let session = await h.session(device)
        let index = VaultIdIndex(session: session, type: "report")
        let reports = VaultDailyReportRepository(session: session, index: index)
        let encouragements = VaultEncouragementRepository(session: session, index: index)
        let facts = VaultUserFactRepository(session: session)
        try await reports.save(report("2026-12-01_1764547200000", date: "2026-12-01", findings: "Found"))
        try await encouragements.save([EncouragementMessage(
            id: "2026-12-01_morning", timeOfDay: .morning, text: "Begin.", createdAt: at(base), deliveredAt: at(base))], inputs: nil)
        try await facts.save(fact("fact-a", statement: "One."))
        _ = await device.engine.drain()

        // Asked by ID or by day: catalog lookups only, never the vault head.
        session.resetStats()
        _ = try await encouragements.message(id: "2026-12-01_morning")
        _ = try await encouragements.messages(forDateKey: "2026-12-01")
        _ = try await encouragements.hasBatch(forDateKey: "2026-12-01")
        _ = try await encouragements.inputs(forDateKey: "2026-12-01")
        _ = try await facts.state()
        XCTAssertEqual(session.stats.headReads, 0)
        XCTAssertEqual(session.stats.wholeLibraryReads, 0)

        // A listing reads the head once per index, however often it is asked.
        _ = try await reports.recentReports(limit: 10, after: nil)
        _ = try await reports.report(for: "2026-12-01")
        _ = try await encouragements.recentDelivered(limit: 10, before: at(base + 10), after: nil)
        XCTAssertEqual(session.stats.headReads, 1)
        _ = try await facts.all()
        XCTAssertEqual(session.stats.headReads, 2)

        // The facts of a session are decoded once: a second turn reads nothing.
        session.resetStats()
        let again = try await facts.all()
        XCTAssertEqual(again.count, 1)
        XCTAssertEqual(session.stats, VaultReadStats())
    }

    func testTheIdIndexSurvivesARelaunchWithoutReadingTheHead() async throws {
        let h = try await VaultSyncHarness(uid: MockData.userId)
        let device = try await h.device("a")
        let session = await h.session(device)
        let directory = h.root.appendingPathComponent("index", isDirectory: true)
        let facts = VaultUserFactRepository(session: session, indexDirectory: directory)
        try await facts.save(fact("fact-a", statement: "One."))
        _ = await device.engine.drain()
        _ = try await facts.all()
        try await facts.save(fact("fact-b", statement: "Two.", createdAt: base + 1))
        _ = await device.engine.drain()

        let relaunched = try await h.device("a")
        let next = await h.session(relaunched)
        let listed = try await VaultUserFactRepository(session: next, indexDirectory: directory).all()
        XCTAssertEqual(listed.map(\.id), ["fact-a", "fact-b"])
        XCTAssertEqual(next.stats.headReads, 0)
    }

    // MARK: - Profile

    private func profile() -> UserProfile {
        var profile = UserProfile(
            id: MockData.userId, displayName: "Ada", email: "ada@example.org", photoURL: nil, biography: "",
            createdAt: at(base - 1000), timezone: "Europe/Warsaw", stats: UserProfile.Stats(totalWords: 900))
        profile.details = UserProfile.ProfileDetails()
        return profile
    }

    func testProfileKeepsPersonalTextInTheVaultAndIdentityInTheBase() async throws {
        let h = try await VaultSyncHarness(uid: MockData.userId)
        let device = try await h.device("a")
        let session = await h.session(device)
        let identity = MockProfileRepository(profile: profile())
        let repository = VaultProfileRepository(session: session, base: identity)

        var edited = profile()
        edited.displayName = "Ada L."
        edited.biography = "I row before work."
        edited.timezone = "Asia/Tokyo"
        edited.details.goals = "Sleep earlier"
        edited.details.hobbies = "Rowing"
        edited.summaryConfig = UserProfile.SummaryConfig(wordLength: 80, systemPrompt: "Be brief.")
        edited.dailyPrompt = UserProfile.DailyPrompt(
            text: "What did the water teach you?", date: at(base), sourceEntryIds: ["e1"],
            prompts: [DailyPromptItem(area: "Health", text: "What did the water teach you?", storyType: nil),
                      DailyPromptItem(area: "Work", text: "What can wait?", storyType: "turning-point")])
        try await repository.update(edited)

        // The base saw the identity fields and none of the personal text.
        XCTAssertNil(identity.lastSaved)
        XCTAssertEqual(identity.currentProfile?.displayName, "Ada L.")
        XCTAssertEqual(identity.currentProfile?.biography, "")
        XCTAssertEqual(identity.currentProfile?.timezone, "Europe/Warsaw")
        XCTAssertNil(identity.currentProfile?.dailyPrompt)

        // Readable at once from the staged change, and unchanged after the commit.
        let staged = await first(repository.profile())
        XCTAssertEqual(staged, edited)
        let drained = await device.engine.drain()
        XCTAssertEqual(drained.phase, .idle)
        let committed = await first(repository.profile())
        XCTAssertEqual(committed, edited)

        let vault = try await h.vault()
        let records = Dictionary(uniqueKeysWithValues: vault.state.liveRecords.map { ($0.id, $0) })
        let stored = try XCTUnwrap(records["profile"])
        XCTAssertEqual(stored.type, "profile")
        XCTAssertEqual(stored.json["createdAtMs"]?.safeInt, base - 1000)
        XCTAssertEqual(VaultSealedField(json: stored.json["fields"]?["biography"])?.aad, "users.biography")
        XCTAssertEqual(VaultSealedField(json: stored.json["fields"]?["profileDetails.goals"])?.aad, "users.profileDetails.goals")
        XCTAssertEqual(try open(h, stored, "profileDetails.hobbies"), "Rowing")
        let preferences = try XCTUnwrap(records["preferences"])
        XCTAssertEqual(preferences.type, "preferences")
        XCTAssertEqual(preferences.json["meta"]?["timezone"]?.stringValue, "Asia/Tokyo")
        XCTAssertEqual(preferences.json["meta"]?["summaryConfig"]?["wordLength"]?.safeInt, 80)
        XCTAssertEqual(VaultSealedField(json: preferences.json["fields"]?["dailyPrompt.text"])?.aad, "users.dailyPrompt.text")
        let list = preferences.json["lists"]?["dailyPrompt.prompts"]?.arrayValue ?? []
        XCTAssertEqual(list.count, 2)
        XCTAssertEqual(VaultSealedField(json: list.first)?.aad, "users.dailyPrompt.prompts.text")
        XCTAssertEqual(preferences.json["meta"]?["dailyPrompt"]?["dateMs"]?.safeInt, base)
        XCTAssertEqual(preferences.json["meta"]?["dailyPrompt"]?["prompts"]?.arrayValue?.last?["area"]?.stringValue, "Work")
        XCTAssertNil(preferences.json["meta"]?["dailyPrompt"]?["text"])

        // Profile reads are two records by ID: no listing, no head.
        session.resetStats()
        _ = await first(repository.profile())
        XCTAssertEqual(session.stats.headReads, 0)
        XCTAssertEqual(session.stats.timelinePages, 0)
        XCTAssertEqual(session.stats.itemLookups, 1)
    }

    func testProfileEditsOnlyWhatChangedAndClearsADetail() async throws {
        let h = try await VaultSyncHarness(uid: MockData.userId)
        let device = try await h.device("a")
        let session = await h.session(device)
        let identity = MockProfileRepository(profile: profile())
        let repository = VaultProfileRepository(session: session, base: identity)
        var edited = profile()
        edited.biography = "First."
        edited.details.goals = "Sleep earlier"
        try await repository.update(edited)
        _ = await device.engine.drain()
        let revision = try await h.vault().revision

        // Saving the same profile again writes nothing.
        try await repository.update(edited)
        _ = await device.engine.drain()
        let unchanged = try await h.vault().revision
        XCTAssertEqual(unchanged, revision)

        edited.details.goals = "  "
        try await repository.update(edited)
        _ = await device.engine.drain()
        let stored = try await h.vault().state.liveRecords.first { $0.id == "profile" }
        XCTAssertNil(stored?.json["fields"]?["profileDetails.goals"])
        XCTAssertEqual(try open(h, try XCTUnwrap(stored), "biography"), "First.")
        let read = await first(repository.profile())
        XCTAssertNil(read.flatMap { $0 }?.details.goals)
        XCTAssertEqual(read.flatMap { $0 }?.biography, "First.")
    }

    func testProfileCountersConsentAndOnboardingGoWhereTheyBelong() async throws {
        let h = try await VaultSyncHarness(uid: MockData.userId)
        let device = try await h.device("a")
        let session = await h.session(device)
        let identity = MockProfileRepository(profile: profile())
        let repository = VaultProfileRepository(session: session, base: identity)

        try await repository.addTotalWords(delta: 12)
        try await repository.recordPromptAnswered()
        try await repository.recordTimeSpent(minutes: 3)
        XCTAssertEqual(identity.recordedDeltas, [12])
        XCTAssertEqual(identity.currentProfile?.stats.promptsAnswered, 1)
        XCTAssertEqual(identity.currentProfile?.totalMinutesInApp, 3)
        let pending = await device.engine.pendingOperations()
        XCTAssertTrue(pending.isEmpty, "Counters never reach the vault")

        // An onboarding answer is personal text: it lands in the vault, not in the base.
        guard let field = ProfileFieldCatalog.all.first(where: { $0.get(profile()).isEmpty }) else {
            throw XCTSkip("No empty profile field to fill")
        }
        try await repository.mergeOnboardingDraft([field.key: "From onboarding"], overwriteExisting: false)
        let merged = await first(repository.profile())
        XCTAssertEqual(merged.flatMap { $0 }.map(field.get), "From onboarding")
        XCTAssertNil(identity.lastSaved)
    }
}
