import Foundation
import NaturalLanguage

/// Offline RAG over an account's cached journal passages. One actor owns the
/// sentence encoder, which NaturalLanguage does not support calling concurrently.
actor LocalSemanticRetriever {
    struct Match: Sendable {
        let entryID: String
        let passage: String
    }

    typealias Encoder = (String) -> [Double]?
    typealias EncoderFactory = @Sendable (NLLanguage) -> Encoder?

    private let makeEncoder: EncoderFactory
    private var owner: String?
    private var language: NLLanguage?
    private var encoder: Encoder?
    private var vectors: [String: [Float]] = [:]

    init(makeEncoder: @escaping EncoderFactory = { language in
        guard let embedding = NLEmbedding.sentenceEmbedding(for: language) else { return nil }
        return { embedding.vector(for: $0) }
    }) {
        self.makeEncoder = makeEncoder
    }

    /// Local models share a small memory budget with speech. The index is
    /// volatile and fills incrementally across turns. Limit new passage
    /// embeddings per turn, and rank every available vector in the bounded corpus.
    func search(query: String, entries: [JournalEntry], accountID: String) throws -> [Match] {
        guard !query.isEmpty, let detected = NLLanguageRecognizer.dominantLanguage(for: query) else { return [] }
        if owner != accountID || language != detected || encoder == nil {
            owner = accountID
            encoder = makeEncoder(detected)
            language = detected
            vectors.removeAll()
        }
        guard let encoder, let queryVector = encoder(query).flatMap(Self.normalized) else { return [] }
        let deadline = ContinuousClock.now + .milliseconds(220)
        var retained = Set<String>()
        var scored: [(Match, Float)] = []
        let corpus = entries.filter { $0.userId == accountID }.sorted {
            $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt > $1.createdAt
        }
        for entry in corpus {
            try Task.checkCancellation()
            guard retained.count < 1024 else { break }
            var best: (Match, Float)?
            entry.content.enumerateSubstrings(in: entry.content.startIndex..., options: [.bySentences]) {
                sentence, _, _, stop in
                guard let sentence else { return }
                var start = sentence.startIndex
                while start < sentence.endIndex {
                    if Task.isCancelled || retained.count >= 1024 { stop = true; break }
                    let end = sentence.index(start, offsetBy: 300, limitedBy: sentence.endIndex) ?? sentence.endIndex
                    let passage = String(sentence[start..<end])
                    retained.insert(passage)
                    var vector = self.vectors[passage]
                    if vector == nil, ContinuousClock.now < deadline {
                        vector = encoder(passage).flatMap(Self.normalized)
                        self.vectors[passage] = vector
                    }
                    if let vector, vector.count == queryVector.count {
                        let similarity = zip(queryVector, vector).reduce(Float(0)) { $0 + $1.0 * $1.1 }
                        if similarity > 0, similarity > (best?.1 ?? 0) {
                            best = (Match(entryID: entry.id, passage: passage), similarity)
                        }
                    }
                    if end == sentence.endIndex { break }
                    start = sentence.index(end, offsetBy: -60)
                }
            }
            if let best { scored.append(best) }
        }
        try Task.checkCancellation()
        vectors = vectors.filter { retained.contains($0.key) }
        return scored.sorted {
            $0.1 == $1.1 ? $0.0.entryID < $1.0.entryID : $0.1 > $1.1
        }.prefix(2).map(\.0)
    }

    private static func normalized(_ doubles: [Double]) -> [Float]? {
        let magnitude = sqrt(doubles.reduce(0) { $0 + $1 * $1 })
        guard magnitude.isFinite, magnitude > 0 else { return nil }
        return doubles.map { Float($0 / magnitude) }
    }
}
