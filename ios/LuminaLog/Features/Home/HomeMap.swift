import Foundation

struct HomeMap {
    struct Item: Identifiable {
        let id: String
        let date: Date
        let title: String
        var chat: ChatRoute? = nil
        var persona: Bool { chat != nil }
        var references: Set<String> = []
    }

    struct Edge: Hashable {
        let a: Int
        let b: Int
        init(_ i: Int, _ j: Int) {
            a = min(i, j)
            b = max(i, j)
        }
    }

    let items: [Item]
    let points: [SIMD3<Double>]
    let references: Set<Edge>
    let related: Set<Edge>
    let personas: Set<Int>
    let directEdges: [SIMD2<Int>]
    let similarityEdges: [SIMD2<Int>]

    init(_ rows: [Item], similarity: [GraphLink] = []) {
        let sorted = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            .values.sorted { ($0.date, $0.id) < ($1.date, $1.id) }
        items = sorted
        let indices = Dictionary(uniqueKeysWithValues: sorted.enumerated().map { ($1.id, $0) })
        var direct = Set<Edge>()
        for (i, item) in sorted.enumerated() {
            for id in item.references {
                if let j = indices[id], i != j { direct.insert(Edge(i, j)) }
            }
        }
        references = direct
        related = Set(similarity.compactMap { link -> Edge? in
            guard let a = indices[link.source], let b = indices[link.target], a != b,
                  !sorted[a].persona, !sorted[b].persona else { return nil }
            return Edge(a, b)
        }).subtracting(direct)

        personas = Set(sorted.indices.filter { sorted[$0].persona })
        directEdges = direct.map { SIMD2($0.a, $0.b) }
        similarityEdges = related.map { SIMD2($0.a, $0.b) }

        let start = sorted.first?.date ?? .distantPast
        let duration = sorted.last?.date.timeIntervalSince(start) ?? 0
        // Only X encodes data. A stable disk cross-section keeps simultaneous entries distinct.
        points = sorted.map { item in
            let x = duration > 0 ? 2 * item.date.timeIntervalSince(start) / duration - 1 : 0
            var seed = item.id.utf8.reduce(UInt32(2166136261)) { ($0 ^ UInt32($1)) &* 16777619 }
            // Mix both halves so consecutive IDs don't collapse into a single strip.
            seed = (seed ^ (seed >> 16)) &* 0x85ebca6b
            seed = (seed ^ (seed >> 13)) &* 0xc2b2ae35
            seed ^= seed >> 16
            let angle = Double(seed >> 16) * 2 * .pi / 65536
            let radius = 0.7 * sqrt(Double(seed & 65535) / 65536)
            return SIMD3(x, radius * cos(angle), radius * sin(angle))
        }
    }
}

@MainActor
final class HomeMapModel: ObservableObject {
    @Published private(set) var map: HomeMap?
    @Published private(set) var failed = false
    @Published private(set) var loading = false
    private var loadedRevision: Int?
    private var request = UUID()
    private weak var loadedSession: VaultSession?

    func load(router: VaultBackendRouter?, ai: AIService, refresh: Bool, publishToWidget: Bool = true) async {
        let token = UUID()
        request = token
        failed = false
        loading = true
        defer { if request == token { loading = false } }
        do {
            #if DEBUG
            if router == nil && ScreenshotMode.isEnabled {
                var preview = MockData.journalEntries.map {
                    HomeMap.Item(id: $0.id, date: $0.createdAt, title: $0.title)
                }
                for chat in MockData.chats where chat.personaId != nil {
                    preview.append(.init(id: chat.id, date: chat.createdAt, title: chat.title,
                                         chat: ChatRoute(chat: chat), references: Set([chat.journalId].compactMap { $0 })))
                }
                if CommandLine.arguments.contains("-shot-map-sample"), preview.count >= 5,
                   var example = MockData.chats.first {
                    example.personaId = "demo"
                    let first = preview[0].id
                    let second = preview[1].id
                    preview[0].references = [second, first, "missing"]
                    preview[1].references = [first]
                    preview.append(.init(id: example.id, date: example.createdAt, title: example.title,
                                         chat: ChatRoute(chat: example), references: [first, preview[3].id]))
                    map = HomeMap(preview, similarity: [.init(source: first, target: second, value: 1),
                                                       .init(source: second, target: preview[4].id, value: 0.8)])
                } else {
                    map = HomeMap(preview)
                }
                return
            }
            #endif
            guard let router else { throw VaultCatalogError.accountChanged }
            let session = try await router.vault().session
            _ = try session.key()
            try Task.checkCancellation()
            let revision = session.mapRevision
            if session !== loadedSession { map = nil }
            if !refresh, map != nil, loadedRevision == revision { return }
            loadedRevision = nil
            var rows: [HomeMap.Item] = []
            var batchIDs: [String] = []
            for type in [VaultTimelineType.entry, .conversation] {
                var cursor: String?
                repeat {
                    try Task.checkCancellation()
                    let page = try await session.timelinePage(type, before: cursor, live: true)
                    let key = try session.key()
                    for record in page.records {
                        guard let id = record["id"]?.stringValue,
                              let ms = record["createdAtMs"]?.safeInt else { continue }
                        let persona = type == .conversation
                        if persona && (record["personaId"]?.stringValue ?? "").isEmpty { continue }
                        if persona, let count = record["batchCount"]?.safeInt, count > 0 {
                            batchIDs += (0..<count).map { VaultRecord.messagesBatchId(conversationId: id, batch: $0) }
                        }
                        let chat = persona ? VaultRecordMapping.chat(record, uid: session.uid, key: key) : nil
                        if persona && chat == nil { continue }
                        let title = chat?.title ?? VaultSealedField(json: record["fields"]?["title"])
                            .flatMap { try? key.open($0) } ?? ""
                        var refs = Set((record["links"]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue })
                        if let anchor = record["journalId"]?.stringValue { refs.insert(anchor) }
                        rows.append(.init(id: id, date: VaultRecordMapping.date(ms), title: title,
                                          chat: chat.map { ChatRoute(chat: $0) }, references: refs))
                    }
                    cursor = page.next
                    try Task.checkCancellation()
                    if map == nil && !rows.isEmpty { map = HomeMap(rows) }
                } while cursor != nil
            }
            try Task.checkCancellation()
            map = HomeMap(rows)
            // Read citations in catalog batches, without opening message text or fetching each chat separately.
            var citations: [String: Set<String>] = [:]
            func collect(_ messages: [VaultJSON], for id: String) {
                for message in messages {
                    for source in message["sources"]?.arrayValue ?? [] {
                        if let target = source["journalId"]?.stringValue { citations[id, default: []].insert(target) }
                    }
                }
            }
            let limit = VaultSyncConstants.maxItemIds
            for start in stride(from: 0, to: batchIDs.count, by: limit) {
                try Task.checkCancellation()
                let ids = Array(batchIDs[start..<min(start + limit, batchIDs.count)])
                for batch in try await session.records(ids: ids).values {
                    guard let id = batch["conversationId"]?.stringValue else { continue }
                    collect(batch["messages"]?.arrayValue ?? [], for: id)
                }
            }
            for (id, messages) in await session.overlay().appended { collect(messages, for: id) }
            for i in rows.indices where rows[i].persona {
                let id = rows[i].id
                rows[i].references.formUnion(citations[id] ?? [])
            }
            let links = rows.count > 1 ? try? await ai.journalSimilarityLinks() : nil
            try Task.checkCancellation()
            guard try router.vaultNow().session === session, !session.disposed else {
                throw VaultCatalogError.accountChanged
            }
            _ = try session.key()
            let result = HomeMap(rows, similarity: links ?? [])
            map = result
            if publishToWidget { MirrorWidgetSync.homeDidLoad(result, session: session) }
            loadedSession = session
            loadedRevision = revision
        } catch {
            if !Task.isCancelled && request == token { map = nil; failed = true }
        }
    }
}
