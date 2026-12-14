import Foundation

/// One journal entry matched by Search. The server returns only chunk
/// references (`POST /v1/rag/search`); the title and snippet are decrypted and
/// extracted on this device.
struct SearchResult: Codable, Equatable, Identifiable, Sendable {
    var journalId: String
    var title: String
    var type: JournalType
    var date: String
    /// The matched passage, extracted locally from the decrypted entry.
    var snippet: String
    /// Similarity score of the entry's best matching passage.
    var score: Double

    var id: String { journalId }
}

/// A completed search. An empty `results` means the search ran and nothing matched.
struct JournalSearchOutcome: Equatable, Sendable {
    var results: [SearchResult]
    /// False while the server is still indexing, so some entries may be missing.
    var indexComplete: Bool = true
}

/// Why a search produced no outcome. An empty result is not an error.
enum JournalSearchError: Error, Equatable {
    /// Offline, a network failure, or the search service reported a failure.
    case unavailable
    /// AI data sharing is off for this account. Search never turns it on.
    case consentRequired
    /// The current plan does not include search.
    case planRequired
    /// The server refused the request for another access reason.
    case restricted
    /// The signed-in account changed while the search was in flight.
    case accountChanged
}

extension JournalSearchOutcome {
    /// Build ranked, deduplicated results from chunk hits and the entries they
    /// reference. Each entry appears once, at the rank of its best resolvable
    /// passage. Hits are skipped when their entry is not in `entries`, belongs to
    /// another account, or the chunk index no longer exists in the entry.
    static func results(
        from hits: [ChunkRef],
        entries: [JournalEntry],
        ownerID: String?,
        snippetChars: Int = 200
    ) -> [SearchResult] {
        let byId = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let ranked = hits.enumerated().sorted {
            $0.element.score == $1.element.score ? $0.offset < $1.offset : $0.element.score > $1.element.score
        }.map(\.element)
        var seen = Set<String>()
        var chunkCache: [String: [String]] = [:]
        var out: [SearchResult] = []
        for hit in ranked where !seen.contains(hit.entryId) {
            guard let entry = byId[hit.entryId] else { continue }
            if let ownerID, entry.userId != ownerID { continue }
            let chunks = chunkCache[entry.id] ?? JournalChunker.chunks(of: entry.content)
            chunkCache[entry.id] = chunks
            guard hit.chunkIndex >= 0, hit.chunkIndex < chunks.count else { continue }
            seen.insert(entry.id)
            out.append(SearchResult(
                journalId: entry.id,
                title: entry.title,
                type: entry.type,
                date: dayFormatter.string(from: entry.createdAt),
                snippet: snippet(from: chunks[hit.chunkIndex], limit: snippetChars),
                score: hit.score
            ))
        }
        return out
    }

    private static func snippet(from chunk: String, limit: Int) -> String {
        let trimmed = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        return String(trimmed.prefix(limit)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()
}
