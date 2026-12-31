import Foundation

/// `JournalRepository` on a vault account.
///
/// Lists come from the catalog, 20 references a page, and only the objects
/// those references name are fetched and opened. Writes are staged with the
/// sync engine and return once they are durable on this device. The streams
/// emit from what is known now, then again after every staged or committed
/// change.
@MainActor
final class VaultJournalRepository: JournalRepository {

    private typealias Field = VaultRecordMapping.EntryField

    let session: VaultSession

    init(session: VaultSession) {
        self.session = session
    }

    // MARK: - Reading

    private func decode(_ records: [VaultJSONObject]) throws -> [JournalEntry] {
        let key = try session.key()
        let uid = session.uid
        return records.compactMap { record in
            session.decode(record) { VaultRecordMapping.entry(record, uid: uid, key: key) }
        }
    }

    /// Pages the catalog from `cursor` until `accept` says stop, the limit is reached, or the list ends.
    /// `complete` is false when a record was listed but could not be decoded.
    private func page(from cursor: String?, limit: Int, live: Bool = false, while accept: (JournalEntry) -> Bool = { _ in true }) async throws -> (entries: [JournalEntry], complete: Bool) {
        var out: [JournalEntry] = []
        var complete = true
        var next = cursor
        repeat {
            try Task.checkCancellation()
            let page = try await session.timelinePage(.entry, before: next, live: live)
            let entries = try decode(page.records)
            if entries.count != page.records.count { complete = false }
            for entry in entries {
                guard accept(entry) else { return (out, complete) }
                out.append(entry)
                if out.count >= limit { return (out, complete) }
            }
            next = page.next
        } while next != nil
        return (out, complete)
    }

    /// The cursor that selects items created strictly before `date`. "!" sorts below every item ID.
    private func cursor(before date: Date) -> String { "\(VaultRecordMapping.ms(date)).!" }

    func recentEntries(limit: Int) -> AsyncStream<[JournalEntry]> {
        session.live(types: [VaultRecordType.entry], isRelevant: { _ in true }) { [weak self] in
            guard let self else { return [] }
            return try await self.page(from: nil, limit: limit, live: true).entries
        }
    }

    func entriesSince(_ date: Date) async throws -> [JournalEntry] {
        try await page(from: nil, limit: .max) { $0.createdAt >= date }.entries
    }

    func entries(after: Date?, limit: Int) async throws -> [JournalEntry] {
        try await page(from: after.map(cursor(before:)), limit: limit).entries
    }

    func entriesToday(timezone: TimeZone) -> AsyncStream<[JournalEntry]> {
        session.live(types: [VaultRecordType.entry], isRelevant: { _ in true }) { [weak self] in
            guard let self else { return [] }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timezone
            let startOfDay = calendar.startOfDay(for: VaultRecordMapping.date(self.session.now()))
            return try await self.page(from: nil, limit: .max, live: true) { $0.createdAt >= startOfDay }.entries
        }
    }

    func fetchAllEntries() async throws -> [JournalEntry] {
        try await fetchAllEntriesWithSource().entries
    }

    /// Pages the whole catalog and resolves each page in one batch. Counted, so a
    /// test can prove that no screen depends on it.
    func fetchAllEntriesWithSource() async throws -> (entries: [JournalEntry], isFromServer: Bool) {
        session.countWholeLibraryRead()
        let result = try await page(from: nil, limit: .max)
        return (result.entries, result.complete)
    }

    func fetchEntries(ids: [String]) async throws -> [JournalEntry] {
        try decode(Array(try await session.records(ids: ids).values))
    }

    private func loadEntry(_ id: String) async throws -> JournalEntry? {
        guard let record = try await session.record(id: id) else { return nil }
        return try decode([record]).first
    }

    func entry(id: String) -> AsyncStream<JournalEntry?> {
        session.live(isRelevant: { $0.contains(id) }) { [weak self] in
            try await self?.loadEntry(id)
        }
    }

    func countEntries(on date: Date, excluding draftId: String) async throws -> Int {
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: date)
        guard let end = calendar.date(byAdding: .day, value: 1, to: start) else { return 0 }
        let sameDay = try await page(from: cursor(before: end), limit: .max) { $0.createdAt >= start }.entries
        return sameDay.filter { $0.id != draftId }.count
    }

    // MARK: - Writing

    private func requireEntry(_ id: String) async throws -> VaultJSONObject {
        guard let record = try await session.record(id: id), record["t"]?.stringValue == VaultRecordType.entry else {
            throw JournalRepositoryError.entryNotFound(id: id)
        }
        return record
    }

    private func seal(_ text: String, _ field: String) throws -> VaultSealedField {
        try session.key().seal(text, aad: VaultRecordMapping.entryAAD(field))
    }

    func save(_ entry: JournalEntry) async throws {
        // The local draft and upload journal own progress and retries.
        guard entry.processingStatus == nil || entry.processingStatus == .ready || entry.processingStatus == .transcribing else { return }
        var entry = entry
        entry.processingStatus = nil
        entry.processingError = nil
        let key = try session.key()
        guard let existing = try await session.recordForSave(id: entry.id), existing["t"]?.stringValue == VaultRecordType.entry else {
            let draft = try VaultRecordMapping.entryRecord(
                entry, uid: session.uid, key: key, incarnation: UUID().uuidString.lowercased())
            try await session.stage([.upsert(VaultUpsert(
                id: entry.id, itemType: VaultRecordType.entry, baseRev: nil, result: draft.json, patch: nil,
                onDivergence: .sibling, contentFields: Field.userText))])
            return
        }
        // An overwrite of an existing entry is staged as a patch, so an edit made
        // elsewhere to a part this save does not change is kept.
        let before = VaultRecordMapping.entry(existing, uid: session.uid, key: key)
        var patch = VaultRecordPatch()
        var changedText: [String] = []
        if before?.title != entry.title {
            patch.fields.append((Field.title, try seal(entry.title, Field.title)))
            changedText.append(Field.title)
        }
        if before?.content != entry.content {
            patch.fields.append((Field.content, try seal(entry.content, Field.content)))
            changedText.append(Field.content)
            patch.bumpGraphGeneration = true
        }
        if before?.promptText != entry.promptText {
            patch.fields.append((Field.promptText, try entry.promptText.map { try seal($0, Field.promptText) }))
        }
        patch.meta = VaultRecordMapping.entryMeta(entry)
        for legacy in ["processingStatus", "processingError"] where existing["meta"]?[legacy]?.stringValue != nil {
            patch.meta[legacy] = .null
        }
        if let summary = entry.summary, before?.summary != summary {
            patch.fields.append((Field.summary, try seal(summary.text, Field.summary)))
            patch.meta["summary"] = VaultRecordMapping.generationMeta(summary)
        }
        if let insights = entry.insights, before?.insights != insights {
            patch.fields.append((Field.insights, try seal(insights.text, Field.insights)))
            patch.meta["insights"] = VaultRecordMapping.generationMeta(insights)
        }
        if let prompts = entry.prompts, before?.prompts != prompts {
            patch.prompts = try VaultRecordMapping.sealPrompts(prompts, key: key)
            patch.meta["prompts"] = VaultRecordMapping.promptsMeta(prompts)
        }
        if let map = entry.cognitiveMap, before?.cognitiveMap != map {
            patch.fields.append((Field.cognitiveMap, try VaultRecordMapping.sealCognitiveMap(map, key: key)))
            patch.meta["cognitiveMap"] = VaultRecordMapping.cognitiveMapMeta(map)
        }
        patch.set["wordCount"] = .int(entry.wordCount)
        patch.set["excludeFromShare"] = .bool(entry.excludeFromShare)
        if before?.media != entry.media {
            patch.set["attachments"] = .array(try entry.media.map { try VaultRecordMapping.attachment($0, uid: session.uid).json })
        }
        // Neither local progress nor a timestamp alone constitutes an edit.
        guard !VaultPlanning.sameDraft(patch.applied(to: existing), existing) else { return }
        patch.set["updatedAtMs"] = .int(VaultRecordMapping.ms(entry.updatedAt))
        try await session.stagePatch(existing, itemType: VaultRecordType.entry, patch: patch, userText: changedText)
    }

    func updateAIFields(id: String, title: String?, summary: AIGeneration?, insights: AIGeneration?, prompts: AIPrompts?) async throws {
        let record = try await requireEntry(id)
        var patch = VaultRecordPatch()
        if let title { patch.fields.append((Field.title, try seal(title, Field.title))) }
        if let summary {
            patch.fields.append((Field.summary, try seal(summary.text, Field.summary)))
            patch.meta["summary"] = VaultRecordMapping.generationMeta(summary)
        }
        if let insights {
            patch.fields.append((Field.insights, try seal(insights.text, Field.insights)))
            patch.meta["insights"] = VaultRecordMapping.generationMeta(insights)
        }
        if let prompts {
            patch.prompts = try VaultRecordMapping.sealPrompts(prompts, key: try session.key())
            patch.meta["prompts"] = VaultRecordMapping.promptsMeta(prompts)
        }
        guard patch != VaultRecordPatch() else { return }
        // Generated text is not user text: on a deleted entry it is dropped, never written as a new item.
        try await session.stagePatch(record, itemType: VaultRecordType.entry, patch: patch)
    }

    func updateCognitiveMap(id: String, map: CognitiveMapGeneration) async throws {
        let record = try await requireEntry(id)
        var patch = VaultRecordPatch()
        patch.fields = [(Field.cognitiveMap, try VaultRecordMapping.sealCognitiveMap(map, key: try session.key()))]
        patch.meta["cognitiveMap"] = VaultRecordMapping.cognitiveMapMeta(map)
        try await session.stagePatch(record, itemType: VaultRecordType.entry, patch: patch)
    }

    func appendPhoto(id: String, item: MediaItem) async throws {
        let record = try await requireEntry(id)
        var patch = VaultRecordPatch()
        patch.set["updatedAtMs"] = .int(session.now())
        patch.appendAttachments = [try VaultRecordMapping.attachment(item, uid: session.uid)]
        try await session.stagePatch(record, itemType: VaultRecordType.entry, patch: patch)
    }

    func updateContent(id: String, content: String, wordCount: Int, contentEditedAt: Date, appendedMedia: [MediaItem]) async throws {
        let record = try await requireEntry(id)
        var patch = VaultRecordPatch()
        patch.fields = [(Field.content, try seal(content, Field.content))]
        patch.set["wordCount"] = .int(wordCount)
        patch.set["updatedAtMs"] = .int(session.now())
        patch.meta["contentEditedAtMs"] = .int(VaultRecordMapping.ms(contentEditedAt))
        patch.appendAttachments = try appendedMedia.map { try VaultRecordMapping.attachment($0, uid: session.uid) }
        patch.bumpGraphGeneration = true
        try await session.stagePatch(record, itemType: VaultRecordType.entry, patch: patch, userText: [Field.content])
    }

    func applyEntryEdit(id: String, title: String, content: String, wordCount: Int, contentEditedAt: Date?, edit: EditRecord) async throws {
        let record = try await requireEntry(id)
        var patch = VaultRecordPatch()
        patch.fields = [(Field.title, try seal(title, Field.title)), (Field.content, try seal(content, Field.content))]
        patch.set["wordCount"] = .int(wordCount)
        patch.set["updatedAtMs"] = .int(session.now())
        if let contentEditedAt { patch.meta["contentEditedAtMs"] = .int(VaultRecordMapping.ms(contentEditedAt)) }
        patch.appendEditHistory = (VaultRecordMapping.ms(edit.editedAt), edit.fields)
        patch.bumpGraphGeneration = true
        try await session.stagePatch(record, itemType: VaultRecordType.entry, patch: patch, userText: Field.userText)
    }

    func delete(id: String) async throws {
        try await session.stage([.delete(id: id, itemType: VaultRecordType.entry, deletedAtMs: session.now())])
    }

    func setExcludeFromShare(entryId: String, value: Bool) async throws {
        let record = try await requireEntry(entryId)
        var patch = VaultRecordPatch()
        patch.set["excludeFromShare"] = .bool(value)
        try await session.stagePatch(record, itemType: VaultRecordType.entry, patch: patch)
    }
}
