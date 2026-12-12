import Foundation
import OSLog

/// Keeps "Memory" caught up with journals, voice calls, text chats, and Life Story
/// sittings. Client-driven because the server is zero-knowledge (ADR-0073).
/// Spec: docs/superpowers/specs/2026-12-02-memory-facts-v2-crosslink-design.md.
@MainActor
final class UserFactReconciler {

    struct RunResult: Equatable {
        enum Skip: Equatable { case disabled, noConsent, paused, throttled, notEntitled }
        var batches = 0
        var failed = 0
        var added = 0
        var pruned = 0
        var aborted = false
        var skipped: Skip?
    }

    static let throttleInterval: TimeInterval = 30 * 60
    static let notEntitledBackoff: TimeInterval = 6 * 60 * 60
    static let maxConsecutiveFailures = 2
    static let foregroundBudget = 4
    static let screenBudget = 2

    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "user-facts")

    private let extractor: UserFactExtracting
    private let extractGraphCandidate: (@MainActor (MemoryEpisode, @escaping @MainActor () throws -> Void, @escaping @MainActor () throws -> Void) async throws -> Bool)?
    private let repository: UserFactRepository
    private let loadEntries: @MainActor () async throws -> (entries: [JournalEntry], isFromServer: Bool)
    private let loadChats: (@MainActor () async throws -> (chats: [(Chat, [ChatMessage])], isFromServer: Bool))?
    private let hasConsent: @MainActor () -> Bool
    private let isEnabled: @MainActor () -> Bool
    private let timeZone: @MainActor () -> TimeZone
    private let now: @MainActor () -> Date
    private let makeId: () -> String

    private var inFlight: Task<RunResult, Never>?
    private var immediateInFlight: Set<EvidenceRef> = []
    private var lastRunAt: Date?
    private var notEntitledUntil: Date?
    /// Skipped entries are retried once per launch (see `releaseSkipped`).
    private var releasedSkippedThisLaunch = false
    private var pauseEpoch = 0

    init(
        extractor: UserFactExtracting,
        extractGraphCandidate: (@MainActor (MemoryEpisode, @escaping @MainActor () throws -> Void, @escaping @MainActor () throws -> Void) async throws -> Bool)? = nil,
        repository: UserFactRepository,
        loadEntries: @escaping @MainActor () async throws -> (entries: [JournalEntry], isFromServer: Bool),
        loadChats: (@MainActor () async throws -> (chats: [(Chat, [ChatMessage])], isFromServer: Bool))? = nil,
        hasConsent: @escaping @MainActor () -> Bool,
        isEnabled: @escaping @MainActor () -> Bool = { DevFlags.userFacts },
        timeZone: @escaping @MainActor () -> TimeZone = { .current },
        now: @escaping @MainActor () -> Date = Date.init,
        makeId: @escaping () -> String = { UUID().uuidString }
    ) {
        self.extractor = extractor
        self.extractGraphCandidate = extractGraphCandidate
        self.repository = repository
        self.loadEntries = loadEntries
        self.loadChats = loadChats
        self.hasConsent = hasConsent
        self.isEnabled = isEnabled
        self.timeZone = timeZone
        self.now = now
        self.makeId = makeId
    }

    /// Called by the facts screen when learning is turned off or everything is forgotten,
    /// before it writes. A run in flight stops without writing anything more.
    func pause() {
        pauseEpoch += 1
    }

    /// Immediate single-episode extraction (journal finalize, voice call / Life Story end,
    /// text chat settle). Deduplicated by `episode.ref`, bypasses 30-min throttle.
    @discardableResult
    func extractNow(episode: MemoryEpisode) async -> RunResult {
        var result = RunResult()
        guard isEnabled() else { result.skipped = .disabled; return result }
        guard hasConsent() else { result.skipped = .noConsent; return result }
        let startedAt = now()
        if let until = notEntitledUntil, startedAt < until { result.skipped = .notEntitled; return result }
        guard !immediateInFlight.contains(episode.ref) else { return result }
        immediateInFlight.insert(episode.ref)
        defer { immediateInFlight.remove(episode.ref) }

        let epoch = pauseEpoch
        var isPaused: Bool { pauseEpoch != epoch }

        let facts: [UserFact]
        let state: UserFactExtractionState
        do {
            facts = try await repository.all()
            state = try await repository.state()
        } catch {
            result.aborted = true
            return result
        }
        guard state.learning, !isPaused else { result.skipped = .paused; return result }
        if UserFactPlanner.storedStamp(for: episode.ref, in: state.processed) == episode.stamp {
            return result
        }

        let batch = UserFactPlanner.singleEpisodeBatch(
            episode: episode, facts: facts, now: now(), timeZone: timeZone()
        )
        let response: UserFactsResponse
        do {
            response = try await extractor.extractUserFacts(batch.request)
        } catch {
            if Self.isNotEntitled(error) {
                notEntitledUntil = now().addingTimeInterval(Self.notEntitledBackoff)
            }
            Self.logger.error("user facts: immediate extract failed for \(episode.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            result.failed = 1
            result.aborted = true
            return result
        }

        do {
            let fresh = try await repository.all()
            var latestState = try await repository.state()
            guard latestState.learning, !isPaused else { result.skipped = .paused; return result }
            let outcome = UserFactMerger.apply(
                response.ops, to: fresh, batch: batch, model: response.model,
                now: Self.wholeMillis(now()), makeId: makeId
            )
            for fact in outcome.upserts {
                guard !isPaused else { result.skipped = .paused; return result }
                try await repository.save(fact)
            }
            guard !isPaused else { result.skipped = .paused; return result }
            for (id, stamp) in batch.stamps {
                latestState.processed[id] = stamp
                latestState.failures[id] = nil
            }
            latestState.promptVersion = UserFactPlanner.promptVersion
            try await repository.saveExtractionProgress(latestState)
            if episode.sourceKind == .journal, let extractGraphCandidate {
                _ = try? await extractGraphCandidate(episode, {}, {
                    guard self.pauseEpoch == epoch, self.hasConsent(), self.isEnabled() else { throw GraphCandidateError.staleSession }
                })
            }
            result.batches = 1
            result.added = outcome.added
        } catch {
            Self.logger.error("user facts: immediate save failed: \(error.localizedDescription, privacy: .public)")
            result.aborted = true
        }
        return result
    }

    /// Runs deterministic client-side beat linking when a CognitiveMap finishes generating
    /// for a journal entry that already has citing `UserFact`s.
    func linkBeats(for entry: JournalEntry) async {
        guard isEnabled(), entry.cognitiveMap != nil else { return }
        let epoch = pauseEpoch
        do {
            let facts = try await repository.all()
            let updated = FactBeatLinker.linkFacts(facts, to: entry, now: Self.wholeMillis(now()))
            for fact in updated {
                guard pauseEpoch == epoch else { return }
                try await repository.save(fact)
            }
        } catch {
            Self.logger.error("user facts: beat link failed for \(entry.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// One pass. A call made during a pass joins it instead of starting another.
    /// `force` skips the 30-minute throttle (the facts screen opening, pull to refresh).
    @discardableResult
    func run(budget: Int, force: Bool = false) async -> RunResult {
        if let inFlight { return await inFlight.value }
        let task = Task { await self.perform(budget: budget, force: force) }
        inFlight = task
        let result = await task.value
        inFlight = nil
        return result
    }

    private func perform(budget: Int, force: Bool) async -> RunResult {
        var result = RunResult()
        guard isEnabled() else { result.skipped = .disabled; return result }
        guard hasConsent() else { result.skipped = .noConsent; return result }
        let startedAt = now()
        if let until = notEntitledUntil, startedAt < until { result.skipped = .notEntitled; return result }
        if !force, let last = lastRunAt, startedAt.timeIntervalSince(last) < Self.throttleInterval {
            result.skipped = .throttled; return result
        }
        lastRunAt = startedAt
        let epoch = pauseEpoch
        var isPaused: Bool { pauseEpoch != epoch }

        let entries: [JournalEntry]
        let journalsFromServer: Bool
        var chatPairs: [(Chat, [ChatMessage])] = []
        var chatsFromServer = false
        var facts: [UserFact]
        var state: UserFactExtractionState
        do {
            (entries, journalsFromServer) = try await loadEntries()
            if let loadChats, let loaded = try? await loadChats() {
                chatPairs = loaded.chats
                chatsFromServer = loaded.isFromServer
            }
            facts = try await repository.all()
            state = try await repository.state()
        } catch {
            Self.logger.error("user facts: load failed: \(error.localizedDescription, privacy: .public)")
            result.aborted = true
            return result
        }
        guard state.learning, !isPaused else { result.skipped = .paused; return result }
        state = await releaseSkipped(from: state)

        // Prune journal refs only against a server-confirmed journal list, and chat refs
        // only against a server-confirmed chat list.
        let liveJournalIds: Set<String>? = (journalsFromServer && !entries.isEmpty) ? Set(entries.map(\.id)) : nil
        let liveChatIds: Set<String>? = (chatsFromServer && !chatPairs.isEmpty) ? Set(chatPairs.map(\.0.id)) : nil
        if liveJournalIds != nil || liveChatIds != nil {
            do {
                result.pruned = try await prune(
                    facts: &facts,
                    state: &state,
                    liveJournalIds: liveJournalIds,
                    liveChatIds: liveChatIds,
                    at: startedAt,
                    isPaused: { isPaused }
                )
            } catch {
                Self.logger.error("user facts: prune failed: \(error.localizedDescription, privacy: .public)")
            }
        }

        let currentNow = now()
        let journalEpisodes = entries.compactMap {
            UserFactPlanner.episode(from: $0, now: currentNow, requireSettled: true)
        }
        let chatEpisodes = chatPairs.compactMap { pair in
            UserFactPlanner.episode(from: pair.0, messages: pair.1, now: currentNow, requireSettled: true)
        }
        let episodes = journalEpisodes + chatEpisodes

        let tz = timeZone()
        var remaining = budget
        var consecutiveFailures = 0
        batches: while remaining > 0,
              let batch = UserFactPlanner.nextBatch(episodes: episodes, facts: facts, state: state, now: now(), timeZone: tz) {
            guard !isPaused else { result.skipped = .paused; break batches }
            remaining -= 1
            let response: UserFactsResponse
            do {
                response = try await extractor.extractUserFacts(batch.request)
            } catch {
                if Self.isNotEntitled(error) {
                    notEntitledUntil = now().addingTimeInterval(Self.notEntitledBackoff)
                    result.aborted = true
                    break batches
                }
                Self.logger.error("user facts: batch failed: \(error.localizedDescription, privacy: .public)")
                result.failed += 1
                consecutiveFailures += 1
                var latest = (try? await repository.state()) ?? state
                guard latest.learning, !isPaused else { result.skipped = .paused; break batches }
                for id in batch.entryIds {
                    let count = (latest.failures[id] ?? 0) + 1
                    latest.failures[id] = count
                    if count >= UserFactPlanner.skipAfterFailures, let stamp = batch.stamps[id] {
                        latest.skipped[id] = stamp
                    }
                }
                try? await repository.saveExtractionProgress(latest)
                state = latest
                if consecutiveFailures >= Self.maxConsecutiveFailures {
                    result.aborted = true
                    break batches
                }
                continue batches
            }
            do {
                let fresh = try await repository.all()
                state = try await repository.state()
                guard state.learning, !isPaused else { result.skipped = .paused; break batches }
                let outcome = UserFactMerger.apply(
                    response.ops, to: fresh, batch: batch, model: response.model,
                    now: Self.wholeMillis(now()), makeId: makeId
                )
                for fact in outcome.upserts {
                    guard !isPaused else { result.skipped = .paused; break batches }
                    try await repository.save(fact)
                }
                guard !isPaused else { result.skipped = .paused; break batches }
                for (id, stamp) in batch.stamps {
                    state.processed[id] = stamp
                    state.failures[id] = nil
                }
                state.promptVersion = UserFactPlanner.promptVersion
                try await repository.saveExtractionProgress(state)
                facts = Self.replacing(fresh, with: outcome.upserts)
                result.batches += 1
                result.added += outcome.added
                consecutiveFailures = 0
            } catch {
                Self.logger.error("user facts: save failed: \(error.localizedDescription, privacy: .public)")
                result.aborted = true
                break batches
            }
        }
        // Independently scan already-processed journals as well as new fact
        // batches. Existing encrypted candidate records are skipped. Bound
        // newly submitted requests per pass; the source list is server-read.
        if journalsFromServer, let extractGraphCandidate, !isPaused {
            var attempts = 0
            for episode in journalEpisodes where attempts < budget {
                guard !isPaused, hasConsent(), isEnabled() else { break }
                do {
                    _ = try await extractGraphCandidate(episode, {
                        guard attempts < budget else { throw GraphCandidateError.unavailable }
                        attempts += 1
                    }, {
                        guard self.pauseEpoch == epoch, self.hasConsent(), self.isEnabled() else { throw GraphCandidateError.staleSession }
                    })
                } catch { continue }
            }
        }
        Self.logger.info("user facts: batches \(result.batches) failed \(result.failed) added \(result.added) pruned \(result.pruned)")
        return result
    }

    private func prune(
        facts: inout [UserFact],
        state: inout UserFactExtractionState,
        liveJournalIds: Set<String>?,
        liveChatIds: Set<String>?,
        at date: Date,
        isPaused: () -> Bool
    ) async throws -> Int {
        let (updated, deletedIds) = UserFactMerger.pruneDeletedSources(
            facts, liveJournalIds: liveJournalIds, liveChatIds: liveChatIds, now: date
        )
        for id in deletedIds {
            guard !isPaused() else { return 0 }
            try await repository.delete(id: id)
        }
        for fact in updated {
            guard !isPaused() else { return 0 }
            try await repository.save(fact)
        }
        facts = Self.replacing(facts.filter { !deletedIds.contains($0.id) }, with: updated)

        func keepKey(_ key: String) -> Bool {
            let ref = EvidenceRef(encoded: key)
            switch ref.kind {
            case .journal:
                guard let liveJournalIds else { return true }
                return liveJournalIds.contains(ref.id)
            case .voiceCall, .textChat, .lifeStory:
                guard let liveChatIds else { return true }
                return liveChatIds.contains(ref.id)
            }
        }

        var next = state
        next.processed = next.processed.filter { keepKey($0.key) }
        next.failures = next.failures.filter { keepKey($0.key) }
        next.skipped = next.skipped.filter { keepKey($0.key) }
        if next != state, !isPaused() {
            try await repository.saveExtractionProgress(next)
            state = next
        }
        return updated.count + deletedIds.count
    }

    /// A skip must never be permanent: a server outage fails every batch and would
    /// otherwise mark every journal "skipped" at its stamp for good. Two releases:
    /// - once for state written before `skipRetryVersion` (clears past outage victims
    ///   fully), and
    /// - once per launch (entries get one more attempt; one more failure re-skips them).
    private func releaseSkipped(from state: UserFactExtractionState) async -> UserFactExtractionState {
        var next = state
        let migrate = state.promptVersion < UserFactPlanner.skipRetryVersion
        guard migrate || (!releasedSkippedThisLaunch && !state.skipped.isEmpty) else { return state }
        releasedSkippedThisLaunch = true
        for id in state.skipped.keys {
            next.failures[id] = migrate ? nil : UserFactPlanner.skipAfterFailures - 1
        }
        next.skipped = [:]
        if migrate { next.promptVersion = UserFactPlanner.promptVersion }
        do {
            try await repository.saveExtractionProgress(next)
            return next
        } catch {
            Self.logger.error("user facts: release skipped failed: \(error.localizedDescription, privacy: .public)")
            return state
        }
    }

    private static func isNotEntitled(_ error: Error) -> Bool {
        guard case .httpError(let status, _)? = error as? ProxyAPIError else { return false }
        return status == 402 || status == 403
    }

    private static func replacing(_ facts: [UserFact], with changed: [UserFact]) -> [UserFact] {
        var byId = Dictionary(facts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var order = facts.map(\.id)
        for fact in changed {
            if byId[fact.id] == nil { order.append(fact.id) }
            byId[fact.id] = fact
        }
        return order.compactMap { byId[$0] }
    }

    private static func wholeMillis(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1_000).rounded(.down) / 1_000)
    }
}
