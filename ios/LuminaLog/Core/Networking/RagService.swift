import Foundation

/// One search hit from `POST /v1/rag/search`.
struct ChunkRef: Equatable, Sendable {
    let entryId: String
    let chunkIndex: Int
    let score: Double
    /// Revision of the indexed text, present only for newly indexed data.
    var revision: String? = nil
}

/// Which corpus a search ranks. Older servers ignore the field.
enum RagSearchScope: String, Encodable, Sendable {
    /// Journal entries only (the Search screen).
    case journal
    /// Eligible entries and prior conversations (chat and call turns).
    case conversation
    case threads
}

struct RagSearchRequest: Equatable, Sendable {
    var query: String
    var topK: Int
    var scope: RagSearchScope? = nil
    /// The conversation being answered, so it is never retrieved into itself.
    var excludeThreadId: String? = nil
}

/// `POST /v1/rag/search` result. `available` and `indexComplete` are nil when
/// the server predates them; callers treat nil as available and complete.
struct RagSearchResponse: Equatable, Sendable {
    var hits: [ChunkRef]
    var available: Bool? = nil
    var indexComplete: Bool? = nil
}

/// Server RAG surface. Chunking happens on the client (`JournalChunker`); this only
/// ships chunks to be embedded/stored server-side and returns chunk references. The
/// server holds the vector index; the client never stores vectors.
protocol RagServing {
    func index(entryId: String, type: String, dayIndex: Int, wordCount: Int, chunks: [String]) async throws
    func search(query: String, topK: Int) async throws -> [ChunkRef]
    func search(_ request: RagSearchRequest) async throws -> RagSearchResponse
    func delete(entryId: String) async throws
}

extension RagServing {
    /// Conformers that only know the plain query form report no availability.
    func search(_ request: RagSearchRequest) async throws -> RagSearchResponse {
        RagSearchResponse(hits: try await search(query: request.query, topK: request.topK))
    }
}

/// Narrow seam over `ProxyAPIClient`'s Codable methods so `RagService` is unit-testable
/// without the network. `ProxyAPIClient` satisfies this via a retroactive conformance
/// (its `put(path:body: some Encodable)` / `post<T>(path:body: some Encodable) -> T` /
/// `delete(path:)` match these requirements 1:1).
protocol RagAPI {
    func put<B: Encodable>(path: String, body: B) async throws
    func post<T: Decodable, B: Encodable>(path: String, body: B) async throws -> T
    func delete(path: String) async throws
}

extension ProxyAPIClient: RagAPI {}

final class RagService: RagServing {
    private let api: RagAPI
    init(api: RagAPI) { self.api = api }

    // MARK: - DTOs

    /// `PUT /v1/rag/index` body.
    private struct IndexBody: Encodable {
        let entryId: String
        let type: String
        let dayIndex: Int
        let wordCount: Int
        let chunks: [String]
    }

    /// `POST /v1/rag/search` body. Nil fields are omitted.
    private struct SearchBody: Encodable {
        let queryText: String
        let topK: Int
        let scope: RagSearchScope?
        let excludeThreadId: String?
    }

    /// `POST /v1/rag/search` response:
    /// `{ hits: [{ entryId, chunkIndex, score, revision? }], available?, indexComplete? }`.
    /// A malformed hit is dropped without failing the whole response.
    struct SearchResponse: Decodable {
        let hits: [ChunkRef]
        let available: Bool?
        let indexComplete: Bool?

        private enum CodingKeys: String, CodingKey { case hits, available, indexComplete }

        private struct Hit: Decodable {
            let entryId: String
            let chunkIndex: Int
            let score: Double
            let revision: String?

            private enum CodingKeys: String, CodingKey { case entryId, chunkIndex, score, revision }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                entryId = try c.decode(String.self, forKey: .entryId)
                chunkIndex = try c.decode(Int.self, forKey: .chunkIndex)
                score = try c.decode(Double.self, forKey: .score)
                if let text = try? c.decode(String.self, forKey: .revision) {
                    revision = text
                } else if let number = try? c.decode(Int.self, forKey: .revision) {
                    revision = String(number)
                } else {
                    revision = nil
                }
            }
        }

        private struct Lossy: Decodable {
            let hit: Hit?
            init(from decoder: Decoder) throws { hit = try? Hit(from: decoder) }
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            hits = try c.decode([Lossy].self, forKey: .hits).compactMap(\.hit).filter {
                !$0.entryId.isEmpty && $0.chunkIndex >= 0 && $0.score.isFinite
            }.map {
                ChunkRef(entryId: $0.entryId, chunkIndex: $0.chunkIndex, score: $0.score, revision: $0.revision)
            }
            available = try? c.decodeIfPresent(Bool.self, forKey: .available)
            indexComplete = try? c.decodeIfPresent(Bool.self, forKey: .indexComplete)
        }
    }

    // MARK: - RagServing

    func index(entryId: String, type: String, dayIndex: Int, wordCount: Int, chunks: [String]) async throws {
        // Indexing is never something the person asked for by itself.
        try await AIRequestContext.$origin.withValue(.background) {
            try await api.put(
                path: "/v1/rag/index",
                body: IndexBody(entryId: entryId, type: type, dayIndex: dayIndex, wordCount: wordCount, chunks: chunks)
            )
        }
    }

    func search(query: String, topK: Int) async throws -> [ChunkRef] {
        try await search(RagSearchRequest(query: query, topK: topK)).hits
    }

    func search(_ request: RagSearchRequest) async throws -> RagSearchResponse {
        let res: SearchResponse = try await api.post(
            path: "/v1/rag/search",
            body: SearchBody(
                queryText: request.query, topK: request.topK,
                scope: request.scope, excludeThreadId: request.excludeThreadId
            )
        )
        return RagSearchResponse(hits: res.hits, available: res.available, indexComplete: res.indexComplete)
    }

    func delete(entryId: String) async throws {
        let encoded = entryId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? entryId
        try await api.delete(path: "/v1/rag/\(encoded)")
    }
}
