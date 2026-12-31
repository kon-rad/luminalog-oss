import Foundation

/// Bridge the native Markdown projection to the existing journal model. Only
/// the in-memory model adapter needs field envelopes. They never go on the wire.
@MainActor
final class MarkdownJournalRepository: JournalRepository {
    let files: MarkdownRepository
    let uid: String
    private static let changed = Notification.Name("ArgoMarkdownChanged")

    init(files: MarkdownRepository, uid: String) {
        self.files = files
        self.uid = uid
    }

    private func entry(_ file: MarkdownFile) throws -> JournalEntry {
        let key = try files.key()
        let content = try file.content()
        let meta = file.header["meta"]
        var source = meta?["source"]?.objectValue ?? [:]
        source["t"] = "entry"
        if source["entryType"] == nil { source["entryType"] = "text" }
        for name in ["id", "createdAtMs", "updatedAtMs"] { source[name] = file.header[name] }
        source["wordCount"] = .int(content.split(whereSeparator: { $0.isWhitespace }).count)
        var values = meta?["extra"]?.objectValue ?? [:]
        values["title"] = file.header["title"]
        values["content"] = .string(content)
        var fields = VaultJSONObject()
        for (name, value) in values.pairs {
            guard let text = value.stringValue else { continue }
            fields[name] = try key.seal(text, aad: VaultRecordMapping.entryAAD(name)).json
        }
        source["fields"] = .object(fields)
        source["prompts"] = .array(try (meta?["prompts"]?.arrayValue ?? []).enumerated().map { i, value in
            guard let text = value.stringValue else { throw MarkdownFile.invalid }
            return try key.seal(text, aad: VaultRecordMapping.promptAAD(i)).json
        })
        guard let entry = VaultRecordMapping.entry(source, uid: uid, key: key) else { throw MarkdownFile.invalid }
        return entry
    }

    private func list(_ heads: [String: MarkdownRepository.Head]) throws -> [JournalEntry] {
        try heads.values.filter { !$0.file.deleted && $0.file.header["kind"] == "entry" }
            .map { try entry($0.file) }.sorted { $0.createdAt > $1.createdAt }
    }

    func fetchAllEntries() async throws -> [JournalEntry] {
        _ = try await files.resume()
        return try list(await files.refresh())
    }
    func fetchAllEntriesWithSource() async throws -> (entries: [JournalEntry], isFromServer: Bool) {
        (try await fetchAllEntries(), true)
    }
    func fetchEntries(ids: [String]) async throws -> [JournalEntry] {
        let wanted = Set(ids)
        return try await fetchAllEntries().filter { wanted.contains($0.id) }
    }
    func entries(after: Date?, limit: Int) async throws -> [JournalEntry] {
        let rows = try await fetchAllEntries()
        return Array(rows.filter { $0.createdAt > (after ?? .distantPast) }.prefix(limit))
    }
    func countEntries(on date: Date, excluding draftId: String) async throws -> Int {
        try await fetchAllEntries().filter { $0.id != draftId && Calendar.current.isDate($0.createdAt, inSameDayAs: date) }.count
    }

    private func watch<T>(_ select: @escaping ([JournalEntry]) -> T) -> AsyncStream<T> {
        AsyncStream { continuation in
            let task = Task { @MainActor in
                defer { continuation.finish() }
                if let cached = try? list(files.reopen()), !cached.isEmpty { continuation.yield(select(cached)) }
                while !Task.isCancelled {
                    if let rows = try? await fetchAllEntries() { continuation.yield(select(rows)) }
                    try? await Task.sleep(for: .seconds(30))
                }
            }
            let observer = NotificationCenter.default.addObserver(forName: Self.changed, object: nil, queue: .main) { _ in
                Task { @MainActor in
                    if let rows = try? self.list(self.files.reopen()) { continuation.yield(select(rows)) }
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
                NotificationCenter.default.removeObserver(observer)
            }
        }
    }
    func recentEntries(limit: Int) -> AsyncStream<[JournalEntry]> { watch { Array($0.prefix(limit)) } }
    func entry(id: String) -> AsyncStream<JournalEntry?> { watch { $0.first { $0.id == id } } }
    func entriesToday(timezone: TimeZone) -> AsyncStream<[JournalEntry]> {
        var cal = Calendar.current
        cal.timeZone = timezone
        return watch { $0.filter { cal.isDateInToday($0.createdAt) } }
    }

    private func base(_ id: String) throws -> MarkdownRepository.Head? {
        try files.reopen().values.first { $0.file.header["kind"] == "entry" && $0.file.header["id"] == .string(id) }
    }

    private func commit(_ file: MarkdownFile?, base: MarkdownRepository.Head?, uploads: [VaultJSON] = []) async throws {
        let id = try files.stage(file, base: base, uploads: uploads)
        _ = try await files.retry(id)
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    func save(_ entry: JournalEntry) async throws {
        guard entry.userId == uid else { throw VaultError.key("Journal owner changed") }
        let previous = try base(entry.id)
        var existing = 0
        if let previous {
            guard !previous.file.deleted else { throw JournalRepositoryError.entryNotFound(id: entry.id) }
            let old = try self.entry(previous.file)
            guard entry.media.starts(with: old.media) else { throw MarkdownFile.invalid }
            existing = old.media.count
        }
        let key = try files.key()
        let draft = try VaultRecordMapping.entryRecord(entry, uid: uid, key: key, incarnation: UUID().uuidString)
        var file = previous?.file ?? MarkdownFile(header: ["format": "argo-md/1", "kind": "entry",
            "id": .string(entry.id), "createdAtMs": .int(VaultRecordMapping.ms(entry.createdAt)), "assets": []], body: "")
        file.body = entry.content + (file.header["meta"]?["generatedSuffix"]?.stringValue ?? "")
        file.header["title"] = .string(entry.title)
        file.header["updatedAtMs"] = .int(max(file.header["updatedAtMs"]?.safeInt ?? 0, VaultRecordMapping.ms(entry.updatedAt)))
        var meta = file.header["meta"]?.objectValue ?? [:]
        var source = meta["source"]?.objectValue ?? draft.json
        var uploads: [VaultJSON] = []
        var media = meta["media"]?.objectValue ?? [:]
        var attachments = previous?.file.header["meta"]?["source"]?["attachments"]?.arrayValue ?? []
        var assets = file.assets
        var suffix = meta["generatedSuffix"]?.stringValue ?? ""
        for item in (draft.json["attachments"]?.arrayValue ?? []).dropFirst(existing) {
            guard let ref = item["ref"]?.stringValue, item["thumbnailRef"]?.stringValue == nil else {
                throw MarkdownFile.invalid
            }
            let pair = try files.prepared(ref)
            guard let digest = pair.asset["digest"]?.stringValue else { throw MarkdownFile.invalid }
            media[ref] = .string(digest)
            attachments.append(item)
            assets.append(pair.asset)
            uploads.append(pair.upload)
            let prefix = item["kind"] == "image" ? "!" : ""
            suffix += "\n\n" + prefix + "[attachment](../assets/" + digest + ")"
        }
        if !uploads.isEmpty {
            file.header["assets"] = .array(assets)
            file.body = entry.content + suffix
            meta["generatedSuffix"] = .string(suffix)
            meta["media"] = .object(media)
            source["attachments"] = .array(attachments)
        }
        source["fields"] = nil
        source["prompts"] = nil
        source["wordCount"] = .int(entry.wordCount)
        source["excludeFromShare"] = .bool(entry.excludeFromShare)
        source["updatedAtMs"] = file.header["updatedAtMs"]
        var details = source["meta"]?.objectValue ?? [:]
        for (name, value) in draft.json["meta"]?.objectValue?.pairs ?? [] { details[name] = value }
        source["meta"] = .object(details)
        meta["source"] = .object(source)
        var extra = meta["extra"]?.objectValue ?? [:]
        for (name, value) in draft.json["fields"]?.objectValue?.pairs ?? [] where name != "title" && name != "content" {
            guard let field = VaultSealedField(json: value) else { throw MarkdownFile.invalid }
            extra[name] = .string(try key.open(field))
        }
        meta["extra"] = .object(extra)
        if let prompts = draft.json["prompts"]?.arrayValue, !prompts.isEmpty {
            meta["prompts"] = .array(try prompts.map {
                guard let field = VaultSealedField(json: $0) else { throw MarkdownFile.invalid }
                return .string(try key.open(field))
            })
        }
        file.header["meta"] = .object(meta)
        try await commit(file, base: previous, uploads: uploads)
    }

    private func change(_ id: String, _ apply: (inout JournalEntry) -> Void) async throws {
        guard let head = try base(id), !head.file.deleted else { throw JournalRepositoryError.entryNotFound(id: id) }
        var value = try entry(head.file)
        apply(&value)
        value.updatedAt = Date()
        try await save(value)
    }
    func appendPhoto(id: String, item: MediaItem) async throws {
        try await change(id) { $0.media.append(item) }
    }

    func updateContent(id: String, content: String, wordCount: Int, contentEditedAt: Date, appendedMedia: [MediaItem]) async throws {
        try await change(id) {
            $0.content = content
            $0.wordCount = wordCount
            $0.contentEditedAt = contentEditedAt
            $0.media.append(contentsOf: appendedMedia)
        }
    }
    func applyEntryEdit(id: String, title: String, content: String, wordCount: Int, contentEditedAt: Date?, edit: EditRecord) async throws {
        try await change(id) {
            $0.title = title
            $0.content = content
            $0.wordCount = wordCount
            if let contentEditedAt { $0.contentEditedAt = contentEditedAt }
            $0.editHistory.append(edit)
        }
    }
    func updateAIFields(id: String, title: String?, summary: AIGeneration?, insights: AIGeneration?, prompts: AIPrompts?) async throws {
        try await change(id) {
            if let title { $0.title = title }
            if let summary { $0.summary = summary }
            if let insights { $0.insights = insights }
            if let prompts { $0.prompts = prompts }
        }
    }
    func updateCognitiveMap(id: String, map: CognitiveMapGeneration) async throws {
        try await change(id) { $0.cognitiveMap = map }
    }
    func setExcludeFromShare(entryId: String, value: Bool) async throws {
        try await change(entryId) { $0.excludeFromShare = value }
    }
    func delete(id: String) async throws {
        guard let head = try base(id) else { throw JournalRepositoryError.entryNotFound(id: id) }
        try await commit(nil, base: head)
    }
}
