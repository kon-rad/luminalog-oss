import Foundation

/// Candidate extraction is a separate, opt-in request. Every source is read
/// from the confirmed owner-scoped server before plaintext leaves the device;
/// the encrypted repository rechecks the current journal in its transaction.
@MainActor
final class GraphCandidateExtraction {
    typealias Validate = @MainActor () throws -> Void
    /// Version of the extraction contract, not a source edit timestamp.
    static let extractionVersion: Int64 = 1
    private let extractor: UserFactExtracting
    private let read: @MainActor (String) async throws -> GraphEvidenceSource
    private let load: @MainActor (GraphCandidateSource, @escaping Validate) async throws -> GraphCandidateRecord?
    private let save: @MainActor (GraphCandidateRecord, GraphCandidateSource, @escaping Validate) async throws -> Void

    init(extractor: UserFactExtracting,
         read: @escaping @MainActor (String) async throws -> GraphEvidenceSource,
         load: @escaping @MainActor (GraphCandidateSource, @escaping Validate) async throws -> GraphCandidateRecord?,
         save: @escaping @MainActor (GraphCandidateRecord, GraphCandidateSource, @escaping Validate) async throws -> Void) {
        self.extractor = extractor; self.read = read; self.load = load; self.save = save
    }

    @discardableResult
    func extract(episode: MemoryEpisode, onAttempt: @MainActor () throws -> Void = {}, validate: @escaping Validate) async throws -> Bool {
        try validate()
        guard episode.sourceKind == .journal,
              (try GraphEvidenceReference(episode.id)).kind == .journal else { throw GraphCandidateError.invalidSource }
        let verified = try await read(episode.id)
        try validate()
        guard let generation = verified.generation, generation > 0, generation <= 9_007_199_254_740_991,
              verified.sourceID == episode.id, verified.passages.count == 1,
              let body = verified.passages.first, body.id == "body", body.text.utf8.count <= 64_000 else {
            throw GraphCandidateError.invalidSource
        }
        let source = GraphCandidateSource(sourceID: episode.id, revision: Self.extractionVersion,
                                          sourceDigest: verified.digest, userPassages: [body.text], sourceGeneration: generation)
        if try await load(source, validate) != nil { try validate(); return false }
        try validate()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]
        let input = UserFactsEntryInput(id: episode.id, sourceKind: "journal", date: formatter.string(from: episode.date), title: "Journal",
            text: String(body.text.prefix(UserFactPlanner.entryMaxChars)), sourceRevision: Self.extractionVersion,
            sourceDigest: verified.digest)
        var request = UserFactsRequest(entries: [input], facts: [], rejected: [])
        request.includeGraphCandidates = true
        try onAttempt()
        let response = try await extractor.extractUserFacts(request)
        try validate()
        guard let records = response.graphCandidates, records.count <= 1 else { throw GraphCandidateError.malformedRecord }
        // The server extracts suggestions but does not attest source generation.
        // Bind the locally verified generation, never model-supplied metadata.
        let output = records.first
        let candidate = GraphCandidateRecord(version: output?.version ?? 1, sourceID: output?.sourceID ?? episode.id,
            sourceRevision: output?.sourceRevision ?? Self.extractionVersion,
            sourceDigest: output?.sourceDigest ?? verified.digest, mentions: output?.mentions ?? [],
            relationships: output?.relationships ?? [], sourceGeneration: generation)
        try GraphCandidateValidator.validate(candidate, against: source)
        try await save(candidate, source, validate)
        try validate()
        return true
    }
}
