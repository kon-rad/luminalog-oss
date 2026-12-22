import Foundation
import UIKit
import OSLog

extension Notification.Name {
    static let aboutMeFactsChanged = Notification.Name("aboutMeFactsChanged")
}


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
    /// Each batch reads up to 8 entries. A foreground run drains a backlog by itself and stops
    /// early when nothing is pending or two batches in a row fail.
    static let foregroundBudget = 40
    static let screenBudget = 40

    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "user-facts")

    private let extractor: UserFactExtracting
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
            // Memory is automatic work: tagged so it draws on the automatic share.
            response = try await AIRequestContext.$origin.withValue(.background) {
                try await extractor.extractUserFacts(batch.request)
            }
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
            guard !isPaused else { result.skipped = .paused; return result }
            for (id, stamp) in batch.stamps {
                latestState.processed[id] = stamp
                latestState.failures[id] = nil
            }
            latestState.promptVersion = UserFactPlanner.promptVersion
            try await repository.saveBatch(outcome.upserts, progress: latestState)
            if !outcome.upserts.isEmpty { NotificationCenter.default.post(name: .aboutMeFactsChanged, object: nil) }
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
            guard pauseEpoch == epoch, !updated.isEmpty else { return }
            try await repository.saveBatch(updated, progress: nil)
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
        // A long backlog run must survive the user leaving the app mid-way.
        var assertion = UIBackgroundTaskIdentifier.invalid
        assertion = UIApplication.shared.beginBackgroundTask(withName: "user-facts") {
            UIApplication.shared.endBackgroundTask(assertion)
            assertion = .invalid
        }
        let result = await task.value
        if assertion != .invalid { UIApplication.shared.endBackgroundTask(assertion) }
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
        state = await rebuildRecent(from: state, entries: entries)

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
        // Counts only, never content: why a run found nothing to read.
        let notReady = entries.filter { ($0.processingStatus ?? .ready) != .ready }.count
        let transcribing = entries.filter { $0.transcriptStatus == .processing }.count
        let empty = entries.filter { $0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
        let stillSettling = entries.count - UserFactPlanner.pending(entries: entries, state: state, now: currentNow).count
        let weekAgo = currentNow.addingTimeInterval(-14 * 86_400)
        let statusCounts = Dictionary(grouping: entries.filter { ($0.processingStatus ?? .ready) != .ready }, by: { $0.processingStatus!.rawValue })
            .map { "\($0.key)=\($0.value.count)(recent \($0.value.filter { $0.createdAt >= weekAgo }.count))" }.sorted().joined(separator: ",")
        let recentTotal = entries.filter { $0.createdAt >= weekAgo }.count
        Self.logger.info("user facts: notReady breakdown \(statusCounts, privacy: .public) recentEntries14d \(recentTotal)")
        Self.logger.info("user facts: entries \(entries.count) server \(journalsFromServer) notReady \(notReady) transcribing \(transcribing) empty \(empty) episodes \(episodes.count) pendingEpisodes \(UserFactPlanner.pending(episodes: episodes, state: state).count) processed \(state.processed.count) skipped \(state.skipped.count) failures \(state.failures.count) facts \(facts.count) learning \(state.learning) promptVersion \(state.promptVersion) handled \(stillSettling) pendingKinds \(UserFactPlanner.pending(episodes: episodes, state: state).map { String($0.ref.encoded.prefix(5)) }.joined(separator: ","))")
        var remaining = budget
        var consecutiveFailures = 0
        batches: while remaining > 0,
              let batch = UserFactPlanner.nextBatch(episodes: episodes, facts: facts, state: state, now: now(), timeZone: tz) {
            guard !isPaused else { result.skipped = .paused; break batches }
            remaining -= 1
            let response: UserFactsResponse
            do {
                response = try await AIRequestContext.$origin.withValue(.background) {
                    try await extractor.extractUserFacts(batch.request)
                }
            } catch {
                // The server refuses a chat or call it will not send to hosted AI (403).
                // That says nothing about the account, so skip those and read the rest;
                // a journal-only 403 is still a consent or entitlement problem below.
                if Self.isForbidden(error) {
                    let conversationIds = batch.entryIds.filter { !$0.hasPrefix("journal:") && $0.contains(":") }
                    if !conversationIds.isEmpty {
                        Self.logger.error("user facts: server refused \(conversationIds.count) conversation(s); skipping them")
                        var latest = (try? await repository.state()) ?? state
                        for id in conversationIds {
                            if let stamp = batch.stamps[id] { latest.skipped[id] = stamp }
                        }
                        try? await repository.saveExtractionProgress(latest)
                        state = latest
                        continue batches
                    }
                }
                if Self.isNotEntitled(error) {
                    Self.logger.error("user facts: not entitled, pausing 6h: \(error.localizedDescription, privacy: .public) kinds \(batch.entryIds.map { String($0.prefix(5)) }.joined(separator: ","), privacy: .public)")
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
                Self.logger.info("user facts: batch ops \(response.ops.count) upserts \(outcome.upserts.count) added \(outcome.added) entries \(batch.entryIds.count) model \(response.model, privacy: .public)")
                guard !isPaused else { result.skipped = .paused; break batches }
                for (id, stamp) in batch.stamps {
                    state.processed[id] = stamp
                    state.failures[id] = nil
                }
                state.promptVersion = UserFactPlanner.promptVersion
                try await repository.saveBatch(outcome.upserts, progress: state)
                if !outcome.upserts.isEmpty { NotificationCenter.default.post(name: .aboutMeFactsChanged, object: nil) }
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
        // Work left over (budget spent): do not make the next foreground wait out the throttle.
        if !result.aborted, result.skipped == nil, !UserFactPlanner.pending(episodes: episodes, state: state).isEmpty {
            lastRunAt = nil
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
        guard !isPaused() else { return 0 }
        if next != state || !updated.isEmpty {
            try await repository.saveBatch(updated, progress: next != state ? next : nil)
            if !updated.isEmpty { NotificationCenter.default.post(name: .aboutMeFactsChanged, object: nil) }
            state = next
        }
        facts = Self.replacing(facts.filter { !deletedIds.contains($0.id) }, with: updated)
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
        // Conversations the server refused (403) stay skipped between launches; only the
        // one-time reset clears them.
        let released = migrate ? Array(state.skipped.keys) : state.skipped.keys.filter { $0.hasPrefix("journal:") }
        for id in released {
            next.failures[id] = migrate ? nil : UserFactPlanner.skipAfterFailures - 1
            next.skipped[id] = nil
        }
        if migrate { next.promptVersion = UserFactPlanner.promptVersion }
        do {
            try await repository.saveExtractionProgress(next)
            return next
        } catch {
            Self.logger.error("user facts: release skipped failed: \(error.localizedDescription, privacy: .public)")
            return state
        }
    }

    /// Developer backfill: launch with `-ll-memory-rebuild-days N` to read journals from the
    /// last N days again. Clears their processed marks once per launch; facts are merged, not duplicated.
    private var rebuiltThisLaunch = false
    private func rebuildRecent(from state: UserFactExtractionState, entries: [JournalEntry]) async -> UserFactExtractionState {
        let days = UserDefaults.standard.integer(forKey: "ll-memory-rebuild-days")
        guard !rebuiltThisLaunch, days > 0 else { return state }
        rebuiltThisLaunch = true
        let cutoff = now().addingTimeInterval(-Double(days) * 86_400)
        var next = state
        var cleared = 0
        for entry in entries where entry.createdAt >= cutoff {
            let ref = EvidenceRef(kind: .journal, id: entry.id)
            if next.processed.removeValue(forKey: ref.encoded) != nil { cleared += 1 }
            next.processed.removeValue(forKey: entry.id)
            next.failures[ref.encoded] = nil
            next.skipped[ref.encoded] = nil
        }
        Self.logger.info("user facts: rebuild last \(days) days, cleared \(cleared) processed marks")
        do { try await repository.saveExtractionProgress(next); return next } catch { return state }
    }

    private static func isForbidden(_ error: Error) -> Bool {
        guard case .httpError(let status, _)? = error as? ProxyAPIError else { return false }
        return status == 403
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
