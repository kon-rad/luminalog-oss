import Foundation
import Combine
import FirebaseFirestore
import Network
import OSLog
import UIKit
import BackgroundTasks

/// Device-local progress only; never written into journal storage.
@MainActor
final class EntryProcessingProgress: ObservableObject {
    static let shared = EntryProcessingProgress()
    @Published private(set) var labels: [String: String] = [:]

    func set(_ label: String, for draftId: String) { labels[draftId] = label }
    func clear(_ draftId: String) { labels[draftId] = nil }
}

private struct HandwritingResponse: Decodable {
    let content: String
    let modelId: String
    let promptId: String
}

// MARK: - Job

/// A draft handed off from the Create screen to be processed in the background.
/// Carries everything the pipeline needs so it can outlive the (dismissed)
/// `CreateEntryViewModel`: typed text, staged attachments, and identity.
@MainActor
struct EntryProcessingJob {
    let draftId: String
    let userId: String
    let promptText: String?
    var attachments: AttachmentSet
    var text: String
    /// When the user tapped Save, becomes the entry's `createdAt` so it sorts
    /// into the list at the moment of saving, not when uploads finish.
    let createdAt: Date

    var type: JournalType { attachments.entryType }
}

// MARK: - Protocol

/// Runs the post-save upload/transcribe pipeline in the background and keeps
/// failed jobs around for in-session retry.
@MainActor
protocol EntryProcessor: AnyObject {
    /// Begin processing a freshly-saved draft (writes the entry immediately,
    /// then uploads/derives/transcribes).
    func enqueue(_ job: EntryProcessingJob)
    /// Re-run a job that previously failed (same draft id, cached successes).
    func retry(draftId: String)
    /// On launch, resume any durable upload journal records: finalize the ones
    /// whose uploads all completed (e.g. via a background-session relaunch), and
    /// restart uploads for the rest.
    func resumePendingJobs() async
    /// On launch, mark any entry that is stranded in a non-terminal state
    /// (`.processing`/`.uploading`/`.saving`/`.transcribing`) with no in-flight
    /// job and no durable record as `.failed`, so it surfaces the Retry button
    /// instead of showing "Processing…" forever.
    func sweepStuckEntries() async
    /// Suspends until the work currently running for this draft ends (success,
    /// failure or parked offline). Returns immediately when nothing is running.
    func waitForCompletion(draftId: String) async
}

extension EntryProcessor {
    func waitForCompletion(draftId: String) async {}
}

// MARK: - Live implementation

/// Default `EntryProcessor`. Held by `AppServices` so its work survives the
/// Create screen dismissing. Writes `processingStatus` transitions to the vault
/// (the list/detail stream them live) and, for voice/video, hands off to the
/// server transcription endpoint once the media exists on the saved entry.
@MainActor
final class BackgroundEntryProcessor: EntryProcessor {

    struct Dependencies {
        let journals: JournalRepository
        let profiles: ProfileRepository
        let ai: AIService
        /// Optional local speech path; nil in legacy and scripted test setups.
        var speech: SpeechTranscriber? = nil
        var auth: AuthService? = nil
        let media: MediaUploader
        let ocr: OCRService
        let transcoder: VideoTranscoder
        let journal: UploadJournal
        let uploadManager: UploadManager
        let finalizer: EntryFinalizer
        /// Durable draft store, the cross-launch retry source. `retry` rebuilds a
        /// whole job from the retained (handed-off) draft when the in-memory job and
        /// any upload-journal record are gone (the "Try again after relaunch" fix).
        let drafts: DraftStore
        var api: ProxyAPIClient? = nil
    }

    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "processor")

    private let deps: Dependencies
    private let connectivity: ConnectivityMonitor?
    private var retryTask: Task<Void, Never>?

    /// In-flight/failed jobs, keyed by draft id. Removed on success.
    private var jobs: [String: EntryProcessingJob] = [:]
    /// Running task per draft, exposed for tests to await completion.
    private var tasks: [String: Task<Void, Never>] = [:]

    // Per-draft caches so a retry only redoes the work that failed.
    private var uploadedItems: [String: [UUID: MediaItem]] = [:]
    private var handwrittenPages: [String: [UUID: String]] = [:]
    /// Model and prompt the server reported for a draft's pages. The API chooses the model, so the entry records what it said.
    private var handwritingMeta: [String: HandwritingTranscription] = [:]
    private var derivedContent: [String: (content: String, status: TranscriptStatus?)] = [:]
    private var stagedTempURLs: [String: Set<URL>] = [:]
    /// Drafts whose pipeline stopped because the device is offline. The entry
    /// shows as saved with a pending-upload marker; they restart on reconnect.
    private var waitingForNetwork: Set<String> = []
    private var rebuildingDrafts: Set<String> = []
    private var activeDrafts: Set<String> = []

    /// Re-entrancy guard for `resumePendingJobs()`. The processor is `@MainActor`,
    /// so a simple bool check-and-set is race-free: two overlapping resume calls
    /// (e.g. launch + scene-activation) can't both process the same records and
    /// double-finalize. Set on entry, cleared via `defer`.
    private var isResuming = false

    init(dependencies: Dependencies, connectivity: ConnectivityMonitor? = nil) {
        self.deps = dependencies
        self.connectivity = connectivity
        if let connectivity {
            connectivity.onReconnect = { [weak self] in
                Task { await self?.resumeAfterReconnect() }
            }
            connectivity.start()
        }
    }

    /// Restarts everything parked offline: in-session jobs, handed-off drafts
    /// whose job was lost (app relaunched while offline), and durable records.
    func resumeAfterReconnect() async {
        guard connectivity?.isOnline != false else { return }
        // A network outage must not leave a durable upload capped or delayed
        // until another launch. Give pending work a fresh opportunity on reconnect.
        for pending in deps.journal.allPending() {
            guard deps.auth == nil || deps.auth?.currentUserId == pending.userId else { continue }
            try? deps.journal.mutate(draftId: pending.draftId) { entry in
                for i in entry.uploads.indices where entry.uploads[i].state != .uploaded {
                    entry.uploads[i].state = .pending
                    entry.uploads[i].attemptCount = 0
                    entry.uploads[i].nextEarliestAttemptEpoch = 0
                }
            }
        }
        let parked = waitingForNetwork
        for draftId in parked {
            if let job = jobs[draftId] { start(job) }
        }
        await resumePendingJobs()
        scheduleRetry()
    }

    // MARK: API

    func enqueue(_ job: EntryProcessingJob) {
        jobs[job.draftId] = job
        if connectivity != nil { JournalUploadRefresh.schedule() }
        start(job)
    }

    func retry(draftId: String) {
        // In-session failed job: rerun the full pipeline (cached successes skip).
        // `process`/`processAudioVisual` re-mark the entry `.uploading`, so the
        // banner already reflects progress.
        if let job = jobs[draftId] {
            guard deps.auth == nil || deps.auth?.currentUserId == job.userId else { return }
            start(job)
            return
        }
        guard connectivity?.isOnline != false else { return }
        // Cross-launch: the in-memory job is gone, but a durable voice/video upload
        // record may survive. Its not-yet-uploaded attachments were CAPPED at
        // `maxAttempts` when they failed, so a bare `startAll` would re-attempt each
        // once and instantly re-cap, the "Retry does nothing" symptom. Give them a
        // FRESH attempt budget (reset attemptCount/backoff/state) and flip the entry
        // back to `.uploading` for visible progress, then restart.
        if let pending = deps.journal.entry(draftId: draftId) {
            guard deps.auth == nil || deps.auth?.currentUserId == pending.userId else { return }
            try? deps.journal.mutate(draftId: draftId) { e in
                for i in e.uploads.indices where e.uploads[i].state != .uploaded {
                    e.uploads[i].state = .pending
                    e.uploads[i].attemptCount = 0
                    e.uploads[i].nextEarliestAttemptEpoch = 0
                }
            }
            tasks[draftId] = Task { [weak self] in
                guard let self else { return }
                await self.markUploading(pending)
                guard let refreshed = self.deps.journal.entry(draftId: draftId) else { return }
                await self.deps.uploadManager.startAll(for: refreshed)
            }
            return
        }
        // Cross-launch with no upload record (text/image, or a voice/video whose
        // record was already cleaned up): rebuild the whole job from the retained
        // handed-off draft, `process` re-marks `.uploading` for feedback.
        if let draft = deps.drafts.load(draftId) {
            guard rebuildingDrafts.insert(draftId).inserted else { return }
            tasks[draftId] = Task { [weak self] in
                guard let self else { return }
                defer { self.rebuildingDrafts.remove(draftId) }
                await UIKitBackgroundActivity().run("Journal entry retry") {
                    await self.rebuildFromDraft(draftId: draftId, draft: draft)
                }
            }
            return
        }
        // Nothing to retry: no in-session job, no durable upload record, no retained
        // draft. The media is genuinely unrecoverable, e.g. a pre-durable-staging
        // entry whose ciphertext was purged before it ever reached S3. There is
        // nothing to re-upload; log it so this is diagnosable rather than a silent
        // no-op. The entry stays `.failed` and the user's recourse is to re-record.
        // (Durable ciphertext staging prevents new entries from reaching this state.)
        Self.logger.error("retry \(draftId, privacy: .public): no job/record/draft, media unrecoverable; user must re-record")
    }

    /// Flip a media entry back to `.uploading` in the vault (mirrors the shape the
    /// finalizer builds) so a cross-launch Retry shows progress instead of leaving
    /// the "Upload didn't finish" banner up while the restarted uploads run.
    private func markUploading(_ pending: PendingEntry) async {
        let entry = JournalEntry(
            id: pending.draftId, userId: pending.userId, type: pending.type,
            title: pending.title, createdAt: pending.createdAt, content: pending.content,
            media: pending.mediaItems, transcriptStatus: pending.transcriptStatus,
            processingStatus: .uploading, wordCount: pending.wordCount,
            promptText: pending.promptText)
        try? await deps.journals.save(entry)
    }

    /// Rebuilds a full `EntryProcessingJob` from a retained draft and runs it.
    /// The draft has no `userId`/`createdAt`, so those are recovered from the
    /// already-saved (failed) entry; attachments are re-materialized to temp copies
    /// by `DraftMediaHydrator` (never referencing durable draft media in place).
    private func rebuildFromDraft(draftId: String, draft: DraftEntry) async {
        // The account-bound draft supplies identity when an offline save never
        // reached the vault; older drafts can use an existing saved entry.
        let savedEntry = await Self.firstEntry(deps.journals.entry(id: draftId), timeout: 3)
        // Legacy drafts without an owner can resume only if a saved entry proves
        // ownership. A current login alone cannot establish who created a draft.
        guard let userId = draft.ownerUserId ?? savedEntry?.userId,
              savedEntry == nil || savedEntry?.userId == userId,
              deps.auth == nil || deps.auth?.currentUserId == userId else {
            Self.logger.error("retry: draft owner unavailable or does not match signed-in account")
            return
        }
        let hydrated = DraftMediaHydrator.hydrate(draft: draft, store: deps.drafts)
        let rebuiltCount = hydrated.attachments.photos.count + hydrated.attachments.audios.count
            + hydrated.attachments.documents.count + (hydrated.attachments.video == nil ? 0 : 1)
        guard hydrated.hydratedDescriptorIds.count == draft.attachments.count,
              rebuiltCount == draft.attachments.count else {
            Self.logger.error("retry: retained draft has an unreadable or missing attachment")
            if var failed = savedEntry {
                failed.processingStatus = .failed
                failed.processingError = "Preparing attachments failed: a saved attachment is unavailable on this device."
                try? await deps.journals.save(failed)
            }
            return
        }
        var attachments = hydrated.attachments
        attachments.handwritten = draft.handwritten
        let job = EntryProcessingJob(
            draftId: draftId,
            userId: userId,
            promptText: draft.promptText,
            attachments: attachments,
            text: draft.text,
            createdAt: savedEntry?.createdAt ?? draft.createdAt
        )
        guard activeDrafts.insert(draftId).inserted else { return }
        defer { activeDrafts.remove(draftId) }
        jobs[draftId] = job
        await process(job)
    }

    /// First value of an entry stream, or nil on timeout/empty. Bounded so an
    /// offline listener that never fires cannot hang a retry.
    private static func firstEntry(_ stream: AsyncStream<JournalEntry?>, timeout: TimeInterval) async -> JournalEntry? {
        await withTaskGroup(of: JournalEntry?.self) { group in
            group.addTask {
                for await entry in stream { return entry }
                return nil
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// Whether the draft is parked until the network returns (test hook / UI).
    func isWaitingForNetwork(draftId: String) -> Bool { waitingForNetwork.contains(draftId) }

    func waitForCompletion(draftId: String) async {
        await tasks[draftId]?.value
    }

    /// The running task for a draft (test hook).
    func task(for draftId: String) -> Task<Void, Never>? { tasks[draftId] }

    /// Whether a job is still tracked (in flight or retained after a failure).
    func hasPendingJob(draftId: String) -> Bool { jobs[draftId] != nil }

    // MARK: Pipeline

    private func start(_ job: EntryProcessingJob) {
        guard deps.auth == nil || deps.auth?.currentUserId == job.userId else { return }
        guard connectivity?.isOnline != false else {
            park(job)
            return
        }
        guard activeDrafts.insert(job.draftId).inserted else { return }
        waitingForNetwork.remove(job.draftId)
        tasks[job.draftId] = Task { [weak self] in
            guard let self else { return }
            defer { self.activeDrafts.remove(job.draftId) }
            await UIKitBackgroundActivity().run("Journal entry processing") {
                await self.process(job)
            }
        }
    }

    private func park(_ job: EntryProcessingJob) {
        waitingForNetwork.insert(job.draftId)
        if connectivity != nil { JournalUploadRefresh.schedule() }
        scheduleRetry()
    }

    private func scheduleRetry() {
        // A path becoming satisfied can precede DNS, auth and backend recovery.
        // Keep retrying transient failures while the app can execute.
        guard connectivity != nil, retryTask == nil else { return }
        retryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard let self, !Task.isCancelled else { return }
                let pending = self.deps.journal.allPending().contains {
                    (self.deps.auth == nil || self.deps.auth?.currentUserId == $0.userId)
                        && !$0.uploads.contains(where: { $0.state == .failed })
                }
                let parked = self.waitingForNetwork.contains {
                    guard let job = self.jobs[$0] else { return false }
                    return self.deps.auth == nil || self.deps.auth?.currentUserId == job.userId
                }
                guard parked || pending else {
                    self.retryTask = nil
                    return
                }
                if self.connectivity?.isOnline == true {
                    await self.resumePendingJobs()
                }
            }
        }
    }

    private func process(_ job: EntryProcessingJob) async {
        guard deps.auth == nil || deps.auth?.currentUserId == job.userId else { return }
        guard connectivity?.isOnline != false else { park(job); return }
        defer { EntryProcessingProgress.shared.clear(job.draftId) }
        EntryProcessingProgress.shared.set("Preparing entry…", for: job.draftId)
        let type = job.type
        let isAudioVisual = (type == .voice || type == .video)

        // Voice/video route through the durable journal + background UploadManager
        // (with a shared finalizer); text/image stay on the inline path below.
        if isAudioVisual {
            await processAudioVisual(job)
            return
        }

        let typed = job.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = await resolvedTitle(for: job)

        var entry = JournalEntry(
            id: job.draftId,
            userId: job.userId,
            type: type,
            title: title,
            createdAt: job.createdAt,
            content: typed,
            media: [],
            transcriptStatus: nil,
            processingStatus: .processing,
            wordCount: WordCount.of(typed),
            promptText: job.promptText
        )

        // Pure-text entries settle instantly, so they skip the placeholder and
        // intermediate writes, one write, like the old synchronous path. Media
        // entries write a placeholder first so they appear in the list while the
        // upload/transcribe runs.
        let needsBackgroundWork = !job.attachments.isEmpty

        var step = "Saving the entry"
        do {
            // 1) Write immediately so the entry appears in the list.
            if needsBackgroundWork {
                try await deps.journals.save(entry)
            }

            // 2) Derive canonical content (image OCR; voice/video stay typed).
            step = type == .hand ? "Transcribing handwritten pages" : "Preparing entry content"
            let derived = try await deriveContent(job)
            entry.content = derived.content
            entry.transcriptStatus = derived.status
            if type == .hand {
                entry.handwritingTranscription = handwritingMeta[job.draftId] ?? HandwritingTranscription(
                    modelId: "unknown", promptId: "handwriting-transcription-v2")
            }
            entry.wordCount = WordCount.of(derived.content)

            // 3) Upload staged media.
            if !job.attachments.isEmpty {
                step = "Uploading attachments"
                entry.processingStatus = .uploading
                try await deps.journals.save(entry)
                entry.media = try await uploadAttachments(job)
            }

            step = "Saving the completed entry"
            EntryProcessingProgress.shared.set("Saving entry…", for: job.draftId)
            // 4) Persist the final content + media, then settle the status.
            if needsBackgroundWork {
                entry.processingStatus = .saving
                try await deps.journals.save(entry)
            }

            entry.processingStatus = .ready
            try await deps.journals.save(entry)

            // 5) Side effects (best-effort; the entry is already saved). Today's
            // goal progress are reconciled from today's entries by the
            // app-level DailyGoalReconciler, so here we only add to the lifetime
            // word odometer.
            do {
                try await deps.profiles.addTotalWords(delta: entry.wordCount)
            } catch {
                Self.logger.error("addTotalWords failed: \(error)")
            }
            if job.promptText != nil {
                do { try await deps.profiles.recordPromptAnswered() }
                catch { Self.logger.error("recordPromptAnswered failed: \(error)") }
            }

            // Text/image just trigger a Chroma index of existing content.
            await deps.ai.requestIndex(journalId: entry.id)

            // The entry is durable now, so its retained handed-off draft (kept only
            // as the cross-launch retry source) is no longer needed. On the failure
            // path below we deliberately keep it so Retry can rebuild.
            deps.drafts.delete(job.draftId)
            handwrittenPages.removeValue(forKey: job.draftId)
            handwritingMeta.removeValue(forKey: job.draftId)
            finish(job, cleanup: true)
        } catch {
            Self.logger.error("Background processing failed for \(job.draftId): \(error)")
            if connectivity?.isOnline == false || ConnectivityMonitor.isOffline(error) || error is CryptoUnavailableError {
                // The durable local draft already represents this pending entry.
                // Do not await another network write while handling an outage.
                park(job)
                return
            }
            entry.processingStatus = .failed
            entry.processingError = "\(step) failed: \(Self.safeProcessingError(error))"
            try? await deps.journals.save(entry)
            // Keep the job (and its caches/temp files) for an in-session retry.
        }
    }

    private static func safeProcessingError(_ error: Error) -> String {
        if let problem = error as? HandwritingError { return problem.localizedDescription }
        if let problem = error as? ProxyAPIError {
            if case .httpError(let status, _) = problem {
                switch status {
                case 401: return "Sign-in expired (HTTP 401). Sign in again."
                case 402: return problem.localizedDescription
                case 403: return "AI access or consent was denied (HTTP 403)."
                case 413: return "The image is too large (HTTP 413)."
                case 429: return "The service is busy (HTTP 429). Try again later."
                default: return "The server returned HTTP \(status)."
                }
            }
            return problem.localizedDescription
        }
        if let problem = error as? URLError {
            return "Network error \(problem.errorCode): \(problem.localizedDescription)"
        }
        return "The operation could not be completed. Please retry."
    }

    private struct HandwritingError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    // MARK: Audio/video pipeline (durable journal + background manager)

    /// Voice/video path: stage encrypted ciphertext on disk + a durable journal
    /// record, write the entry as `.uploading`, then hand off to the background
    /// `UploadManager`. Finalization (status `.saving` → `.transcribing`, the
    /// transcription trigger, and `addTotalWords`) happens inside the manager
    /// via `onFinalize → finalizer.finalize` once every upload completes.
    private func processAudioVisual(_ job: EntryProcessingJob) async {
        let type = job.type
        let typed = job.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = await resolvedTitle(for: job)

        var entry = JournalEntry(
            id: job.draftId,
            userId: job.userId,
            type: type,
            title: title,
            createdAt: job.createdAt,
            content: typed,
            media: [],
            transcriptStatus: nil,
            processingStatus: .processing,
            wordCount: WordCount.of(typed),
            promptText: job.promptText
        )

        do {
            // 1) Placeholder write so the entry appears in the list immediately.
            try await deps.journals.save(entry)

            // 2) Stage encrypted ciphertext + mint stable keys, and SEED the display
            //    cache with each plaintext original so the player card can render &
            //    play LOCALLY the instant `entry.media` is written, no upload wait.
            var uploads: [PendingUpload] = []
            var handedOff = false
            defer {
                // A later attachment can fail before the journal takes ownership.
                if !handedOff {
                    for upload in uploads { try? FileManager.default.removeItem(at: upload.encryptedURL) }
                }
            }
            var mediaItems: [MediaItem] = []
            var extras = job.attachments.documents.map { ($0.id, MediaKind.document, $0.url) }
            for photo in job.attachments.photos {
                let url = try photo.writeToTemporaryFile()
                track(url, draftId: job.draftId)
                extras.append((photo.id, .image, url))
            }
            for (id, kind, url) in extras {
                guard deps.auth == nil || deps.auth?.currentUserId == job.userId else { throw AIModelSettingsError.accountChanged }
                let prepared = try await deps.media.prepareUpload(fileURL: url, kind: kind, journalId: job.draftId)
                await deps.media.cacheLocalOriginal(url, for: prepared.s3Key)
                let item = prepared.mediaItem
                mediaItems.append(item)
                uploads.append(PendingUpload(attachmentId: id, kind: kind, journalId: job.draftId,
                    s3Key: prepared.s3Key, encryptedPath: prepared.encryptedFileURL.path,
                    durationSec: nil, width: item.width, height: item.height, thumbnailS3Key: nil))
            }

            if let video = job.attachments.video {
                guard deps.auth == nil || deps.auth?.currentUserId == job.userId else { throw AIModelSettingsError.accountChanged }
                // Transcode oversized video first; fall back to the original on failure.
                var sourceURL = video.url
                var transcodedURL: URL?
                if await deps.transcoder.shouldTranscode(source: video.url) {
                    let dest = FileManager.default.temporaryDirectory
                        .appendingPathComponent("\(UUID().uuidString).mp4")
                    do {
                        try await deps.transcoder.transcode(source: video.url, to: dest)
                        sourceURL = dest
                        transcodedURL = dest
                    } catch {
                        Self.logger.error("transcode failed, using original: \(error.localizedDescription)")
                    }
                }
                if let transcodedURL { track(transcodedURL, draftId: job.draftId) }

                let prepared = try await deps.media.prepareUpload(
                    fileURL: sourceURL, kind: .video, journalId: job.draftId)
                // Ciphertext temp files are owned by UploadManager (cleaned on
                // success; retained for the journal record on failure), so we do
                // NOT track them for processor cleanup here.
                await deps.media.cacheLocalOriginal(sourceURL, for: prepared.s3Key)
                var item = prepared.mediaItem
                item.durationSec = video.durationSec
                mediaItems.append(item)
                uploads.append(PendingUpload(
                    attachmentId: video.id, kind: .video, journalId: job.draftId,
                    s3Key: prepared.s3Key, encryptedPath: prepared.encryptedFileURL.path,
                    durationSec: video.durationSec, width: item.width, height: item.height,
                    thumbnailS3Key: item.thumbnailS3Key))
                let bytes = Self.fileSize(prepared.encryptedFileURL)
                // Follow-up: cache staged AV uploads per attachment to avoid re-recording media bytes on retry.
                try? await deps.profiles.recordMediaUploaded(kind: .video, bytes: bytes)
            }

            for audio in job.attachments.audios {
                guard deps.auth == nil || deps.auth?.currentUserId == job.userId else { throw AIModelSettingsError.accountChanged }
                let prepared = try await deps.media.prepareUpload(
                    fileURL: audio.url, kind: .audio, journalId: job.draftId)
                // Ciphertext owned by UploadManager (see video branch above).
                await deps.media.cacheLocalOriginal(audio.url, for: prepared.s3Key)
                var item = prepared.mediaItem
                item.durationSec = audio.durationSec
                mediaItems.append(item)
                uploads.append(PendingUpload(
                    attachmentId: audio.id, kind: .audio, journalId: job.draftId,
                    s3Key: prepared.s3Key, encryptedPath: prepared.encryptedFileURL.path,
                    durationSec: audio.durationSec, width: item.width, height: item.height,
                    thumbnailS3Key: item.thumbnailS3Key))
                let bytes = Self.fileSize(prepared.encryptedFileURL)
                // Follow-up: cache staged AV uploads per attachment to avoid re-recording media bytes on retry.
                try? await deps.profiles.recordMediaUploaded(kind: .audio, bytes: bytes)
            }

            // 3) Mark the entry as uploading WITH its media populated so the audio/
            //    video card appears & plays from the seeded local file immediately.
            entry.processingStatus = .uploading
            entry.media = mediaItems
            try await deps.journals.save(entry)

            // 4) Derive content (voice/video content stays the typed text; the
            //    transcript is produced post-upload by the finalizer's recoverer).
            let derived = try await deriveContent(job)
            entry.content = derived.content
            entry.transcriptStatus = derived.status
            entry.wordCount = WordCount.of(derived.content)

            // 5) Persist the durable journal record so uploads survive a relaunch.
            let pending = PendingEntry(
                draftId: job.draftId, userId: job.userId, type: type,
                title: entry.title, content: entry.content, wordCount: entry.wordCount,
                transcriptStatus: entry.transcriptStatus,
                createdAtEpoch: job.createdAt.timeIntervalSince1970,
                promptText: job.promptText, uploads: uploads)
            try deps.journal.upsert(pending)
            handedOff = true

            // 6) Upload in the background; finalize runs inside via onFinalize.
            await deps.uploadManager.startAll(for: pending)

            // 7) Clean up staged temp files (ciphertext is owned by UploadManager).
            finish(job, cleanup: true)
            scheduleRetry()
        } catch {
            Self.logger.error("AV processing failed for \(job.draftId): \(error)")
            if connectivity?.isOnline == false || ConnectivityMonitor.isOffline(error) || error is CryptoUnavailableError {
                // Offline: the recording is safe on this device. Keep the entry
                // looking saved (uploading) and restart when the network returns.
                // The durable local draft already represents this pending entry.
                // Do not await another network write while handling an outage.
                park(job)
                return
            }
            entry.processingStatus = .failed
            try? await deps.journals.save(entry)
            // Keep the job (and its caches/temp files) for an in-session retry.
        }
    }

    func resumePendingJobs() async {
        // Re-entrancy guard: return early if a resume is already in flight so the
        // same durable records can't be finalized twice by overlapping calls.
        if connectivity?.isOnline == false {
            if deps.drafts.all().contains(where: { $0.handedOff && $0.ownerUserId == deps.auth?.currentUserId }) {
                JournalUploadRefresh.schedule()
            }
            return
        }
        guard !isResuming else { return }
        isResuming = true
        defer { isResuming = false }

        // Retry in-session work parked while the network or account key was unavailable.
        for draftId in waitingForNetwork {
            if let job = jobs[draftId] { start(job) }
        }
        // Start unprepared drafts first; one slow upload must not block other
        // locally saved entries from being rebuilt after launch.
        for draft in deps.drafts.all() where draft.handedOff {
            guard draft.ownerUserId == nil || deps.auth == nil || draft.ownerUserId == deps.auth?.currentUserId else { continue }
            guard jobs[draft.draftId] == nil,
                  deps.journal.entry(draftId: draft.draftId) == nil else { continue }
            retry(draftId: draft.draftId)
        }

        let pendingEntries = deps.journal.allPending().filter { pending in
            (deps.auth == nil || deps.auth?.currentUserId == pending.userId)
                && !hasPendingJob(draftId: pending.draftId)
                && !pending.uploads.contains(where: { $0.state == .failed })
        }
        await withTaskGroup(of: Void.self) { group in
            for pending in pendingEntries {
                group.addTask { @MainActor [weak self] in
                    guard let self else { return }
                    if !pending.allUploaded {
                        let missing = pending.uploads.contains { upload in
                            upload.state != .uploaded
                                && !FileManager.default.fileExists(atPath: upload.encryptedPath)
                        }
                        if missing {
                            // The retained original is the recovery source. Rebuild
                            // ciphertext rather than discarding the user's media.
                            if self.deps.drafts.load(pending.draftId) != nil {
                                self.deps.journal.remove(draftId: pending.draftId)
                                self.retry(draftId: pending.draftId)
                            } else {
                                await self.markPendingFailed(pending)
                            }
                            return
                        }
                        let remaining = pending.uploads.filter { $0.state != .uploaded }
                        if !remaining.isEmpty && remaining.allSatisfy({ $0.nextEarliestAttemptEpoch > Date().timeIntervalSince1970 }) {
                            return
                        }
                    }
                    await self.deps.uploadManager.startAll(for: pending)
                }
            }
        }
        scheduleRetry()
    }

    /// Safety net for entries stranded in a non-terminal state with no work
    /// backing them. The canonical case: the app was killed while the pre-upload
    /// transcription ran (before the durable journal record was written), leaving
    /// the entry stuck at `.processing` forever, `resumePendingJobs()` can't
    /// recover it (no record) and the Retry button never shows (it's gated on
    /// `.failed`). We flip such entries to `.failed` so the user can retry/re-record.
    ///
    /// Guards against false positives: skips entries with an in-flight in-session
    /// job, a durable upload record (those resume normally), or that are younger
    /// than `staleAfter` (a just-created entry whose pipeline hasn't reached
    /// durability yet).
    func sweepStuckEntries() async {
        await sweepStuckEntries(staleAfter: 120, now: Date())
    }

    /// Testable core of `sweepStuckEntries()` with injectable staleness + clock.
    func sweepStuckEntries(staleAfter: TimeInterval, now: Date) async {
        let recent: [JournalEntry]
        do {
            recent = try await deps.journals.entries(after: nil, limit: 50)
        } catch {
            Self.logger.error("sweepStuckEntries fetch failed: \(error.localizedDescription)")
            return
        }
        for entry in recent {
            guard let status = entry.processingStatus, status.isNonTerminal else { continue }
            if hasPendingJob(draftId: entry.id) { continue }
            if deps.journal.entry(draftId: entry.id) != nil { continue }
            guard now.timeIntervalSince(entry.updatedAt) >= staleAfter else { continue }
            var failed = entry
            failed.processingStatus = .failed
            do {
                try await deps.journals.save(failed)
                Self.logger.error("Swept stranded entry \(entry.id, privacy: .public) (\(status.rawValue, privacy: .public)) → .failed")
            } catch {
                Self.logger.error("sweepStuckEntries save failed for \(entry.id, privacy: .public): \(error.localizedDescription)")
            }
        }
    }

    /// Write a durable journal record to the vault as `.failed` (mirrors the
    /// `JournalEntry` shape `EntryFinalizer` builds) so a fail-fast resume
    /// surfaces a re-recordable failed entry instead of retrying forever.
    private func markPendingFailed(_ pending: PendingEntry) async {
        var entry = JournalEntry(
            id: pending.draftId, userId: pending.userId, type: pending.type,
            title: pending.title, createdAt: pending.createdAt, content: pending.content,
            media: pending.mediaItems, transcriptStatus: pending.transcriptStatus,
            processingStatus: .failed, wordCount: pending.wordCount)
        try? await deps.journals.save(entry)
    }

    // MARK: Content derivation

    /// Canonical content per type, cached per draft so a retry doesn't redo OCR.
    private func deriveContent(_ job: EntryProcessingJob) async throws -> (content: String, status: TranscriptStatus?) {
        if let cached = derivedContent[job.draftId] { return cached }
        let derived = try await computeDerivedContent(job)
        derivedContent[job.draftId] = derived
        return derived
    }

    private func computeDerivedContent(_ job: EntryProcessingJob) async throws -> (content: String, status: TranscriptStatus?) {
        let typed = job.text.trimmingCharacters(in: .whitespacesAndNewlines)

        switch job.type {
        case .text:
            return (typed, nil)

        case .hand:
            guard let api = deps.api else { throw ProxyAPIError.emptyResponse }
            var pages: [String] = []
            for (index, photo) in job.attachments.photos.enumerated() {
                EntryProcessingProgress.shared.set("Transcribing page \(index + 1) of \(job.attachments.photos.count)…", for: job.draftId)
                if let cached = handwrittenPages[job.draftId]?[photo.id] {
                    pages.append(cached)
                    continue
                }
                guard let image = UIImage(data: photo.imageData),
                      let jpeg = image.jpegData(compressionQuality: 0.85) else {
                    throw HandwritingError(message: "Page \(index + 1): the image could not be read.")
                }
                let result: HandwritingResponse
                let started = Date()
                do {
                    result = try await api.postRaw(
                        path: "/v1/ai/transcribe-handwriting?prompt=v2&models=server", body: jpeg, contentType: "image/jpeg")
                } catch {
                    if ConnectivityMonitor.isOffline(error) { throw error }
                    throw HandwritingError(message: "Page \(index + 1) of \(job.attachments.photos.count): \(Self.safeProcessingError(error))")
                }
                Self.logger.info("Handwriting page \(index + 1)/\(job.attachments.photos.count) transcribed in \(Date().timeIntervalSince(started), privacy: .public) seconds")
                // The API picks the model, so any non-empty model and prompt ID is accepted and recorded.
                guard !result.modelId.isEmpty,
                      !result.promptId.isEmpty,
                      !result.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw HandwritingError(message: "Page \(index + 1): the transcription response was empty or had unexpected model details.")
                }
                handwrittenPages[job.draftId, default: [:]][photo.id] = result.content
                handwritingMeta[job.draftId] = HandwritingTranscription(modelId: result.modelId, promptId: result.promptId)
                pages.append(result.content)
            }
            return (([typed] + pages).filter { !$0.isEmpty }.joined(separator: "\n\n"), .ready)

        case .image:
            var pieces: [String] = []
            var anyFailed = false
            for photo in job.attachments.photos {
                do {
                    let recognized = try await deps.ocr.recognizeText(in: photo.imageData)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !recognized.isEmpty { pieces.append(recognized) }
                } catch {
                    Self.logger.error("OCR failed: \(error)")
                    anyFailed = true
                }
            }
            let joined = ([typed] + pieces)
                .filter { !$0.isEmpty }
                .joined(separator: "\n\n")
            return (joined, anyFailed ? .failed : .ready)

        case .voice, .video:
            // With local speech enabled, transcribe the staged files on device and
            // never send their plaintext audio to /transcribe-clip. Existing users
            // retain the stateless server route when the opt-in flag is off.
            if DevFlags.aiModel1 {
                // Every recording is transcribed in order and the pieces joined, so
                // an entry made of several recordings reads as one transcript.
                let clips = job.attachments.audios
                guard !clips.isEmpty else {
                    // Video-only or unreadable audio: don't leave the entry stuck "transcribing".
                    return (typed, typed.isEmpty ? .failed : .ready)
                }
                do {
                    var spokenPieces: [String] = []
                    var plausible = true
                    let localEnabled = UserDefaults.standard.bool(forKey: "argospeech.localFilePilot")
                    for (index, audio) in clips.enumerated() {
                        EntryProcessingProgress.shared.set("Transcribing audio \(index + 1) of \(clips.count)…", for: job.draftId)
                        let recognized: String
                        if localEnabled, let speech = deps.speech {
                            // A resumed draft must never use a different account's terms.
                            guard deps.auth?.currentUserId == job.userId else {
                                throw SpeechTranscriberError.notAuthorized
                            }
                            recognized = try await speech.transcribeFile(url: audio.url)
                        } else if localEnabled {
                            throw SpeechTranscriberError.unavailable
                        } else {
                            guard let audioData = try? Data(contentsOf: audio.url) else { continue }
                            let contentType = AudioContentType.mime(forPathExtension: audio.url.pathExtension)
                            recognized = try await deps.ai.transcribeClip(audio: audioData, contentType: contentType)
                        }
                        let spoken = recognized.trimmingCharacters(in: .whitespacesAndNewlines)
                        // A transcript too short to be plausible for this much audio (a
                        // word or two for a multi-minute clip) is a provider failure, not
                        // a result. Keep the text we got, but mark `.failed` so the
                        // finalizer's auto-recovery and the Retry affordance engage
                        // instead of the entry looking like a successful one-word note.
                        if !TranscriptPlausibility.isPlausible(spoken, forDurationSec: audio.durationSec) {
                            plausible = false
                        }
                        if !spoken.isEmpty { spokenPieces.append(spoken) }
                    }
                    let joined = ([typed] + spokenPieces).filter { !$0.isEmpty }.joined(separator: "\n\n")
                    if joined.isEmpty { return (joined, .failed) }
                    return (joined, plausible ? .ready : .failed)
                } catch {
                    // A payload-too-large (413) is deterministic, mark it terminal
                    // (`.unsupported`) so the on-launch backfill doesn't re-upload the
                    // same oversized clip forever. Manual Retry still forces a re-run.
                    if (error as? ProxyAPIError)?.isPayloadTooLarge == true {
                        Self.logger.error("clip too large to transcribe; marking unsupported")
                        return (typed, .unsupported)
                    }
                    Self.logger.error("clip transcription failed: \(error.localizedDescription)")
                    // Keep any typed text; the user can re-transcribe from the transcript editor.
                    return (typed, .failed)
                }
            }
            // Server-side Whisper transcribes after save; typed text saves now.
            return (typed, .processing)
        }
    }

    // MARK: Uploads

    /// Sequential uploads; any failure throws (the job is marked failed and
    /// retained). Successful uploads are cached per attachment id so a retry
    /// only re-uploads the items that actually failed.
    private func uploadAttachments(_ job: EntryProcessingJob) async throws -> [MediaItem] {
        let draftId = job.draftId
        var cache = uploadedItems[draftId] ?? [:]
        defer { uploadedItems[draftId] = cache }

        var items: [MediaItem] = []

        for document in job.attachments.documents {
            guard deps.auth == nil || deps.auth?.currentUserId == job.userId else { throw AIModelSettingsError.accountChanged }
            if let cached = cache[document.id] { items.append(cached); continue }
            let item = try await deps.media.upload(fileURL: document.url, kind: .document, journalId: draftId)
            cache[document.id] = item
            items.append(item)
        }
        for (index, photo) in job.attachments.photos.enumerated() {
            EntryProcessingProgress.shared.set("Uploading image \(index + 1) of \(job.attachments.photos.count)…", for: draftId)
            guard deps.auth == nil || deps.auth?.currentUserId == job.userId else { throw AIModelSettingsError.accountChanged }
            if let cached = cache[photo.id] { items.append(cached); continue }
            let fileURL = try photo.writeToTemporaryFile()
            track(fileURL, draftId: draftId)
            let photoBytes = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int) ?? 0
            var item = try await deps.media.upload(fileURL: fileURL, kind: .image, journalId: draftId)
            item.width = photo.pixelWidth
            item.height = photo.pixelHeight
            try? await deps.profiles.recordMediaUploaded(kind: .image, bytes: photoBytes)

            EntryProcessingProgress.shared.set("Uploading preview \(index + 1) of \(job.attachments.photos.count)…", for: draftId)
            if let thumbData = photo.makeThumbnailData(),
               let thumbURL = try? photo.writeThumbnailToTemporaryFile(data: thumbData) {
                track(thumbURL, draftId: draftId)
                let thumbItem = try await deps.media.upload(fileURL: thumbURL, kind: .image, journalId: draftId)
                item.thumbnailS3Key = thumbItem.s3Key
                try? await deps.profiles.recordMediaUploaded(kind: .image, bytes: thumbData.count)
            }

            cache[photo.id] = item
            items.append(item)
        }

        if let video = job.attachments.video {
            if let cached = cache[video.id] {
                items.append(cached)
            } else {
                let videoBytes = (try? FileManager.default.attributesOfItem(atPath: video.url.path)[.size] as? Int) ?? 0
                var item = try await deps.media.upload(fileURL: video.url, kind: .video, journalId: draftId)
                item.durationSec = video.durationSec
                cache[video.id] = item
                items.append(item)
                try? await deps.profiles.recordMediaUploaded(kind: .video, bytes: videoBytes)
            }
        }

        for audio in job.attachments.audios {
            if let cached = cache[audio.id] {
                items.append(cached)
            } else {
                let audioBytes = (try? FileManager.default.attributesOfItem(atPath: audio.url.path)[.size] as? Int) ?? 0
                var item = try await deps.media.upload(fileURL: audio.url, kind: .audio, journalId: draftId)
                item.durationSec = audio.durationSec
                cache[audio.id] = item
                items.append(item)
                try? await deps.profiles.recordMediaUploaded(kind: .audio, bytes: audioBytes)
            }
        }

        return items
    }

    // MARK: Temp-file lifecycle

    private func track(_ url: URL, draftId: String) {
        stagedTempURLs[draftId, default: []].insert(url)
    }

    private static func fileSize(_ url: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
    }

    /// Drops a finished job and (on success) deletes its staged temp files plus
    /// the backing files of its video/audio attachments.
    private func finish(_ job: EntryProcessingJob, cleanup: Bool) {
        if cleanup {
            var urls = stagedTempURLs[job.draftId] ?? []
            if let video = job.attachments.video { urls.insert(video.url) }
            for document in job.attachments.documents { urls.insert(document.url) }
            for audio in job.attachments.audios { urls.insert(audio.url) }
            for url in urls { try? FileManager.default.removeItem(at: url) }
        }
        jobs[job.draftId] = nil
        tasks[job.draftId] = nil
        uploadedItems[job.draftId] = nil
        derivedContent[job.draftId] = nil
        stagedTempURLs[job.draftId] = nil
    }

    // MARK: Helpers

    /// Computes the entry title for a job: prompt text (first line, ≤80 chars)
    /// when answering a prompt, else a date-based title with a same-day suffix.
    private func resolvedTitle(for job: EntryProcessingJob) async -> String {
        if let promptText = job.promptText {
            return Self.promptTitle(promptText)
        }
        return await dateTitle(for: job.createdAt, excluding: job.draftId)
    }

    /// Date-based title for the given day. Appends " N" when N-1 other entries
    /// already exist on that calendar day (e.g. "June 26, 2026 2").
    private func dateTitle(for date: Date, excluding draftId: String) async -> String {
        let base = date.formatted(date: .long, time: .omitted)
        do {
            let count = try await deps.journals.countEntries(on: date, excluding: draftId)
            return count == 0 ? base : "\(base) \(count + 1)"
        } catch {
            Self.logger.error("countEntries failed: \(error.localizedDescription, privacy: .public)")
            return base
        }
    }

    /// First line of the prompt text, truncated to ≤80 chars.
    static func promptTitle(_ promptText: String) -> String {
        let firstLine = promptText
            .split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true)
            .first
            .map { $0.trimmingCharacters(in: .whitespaces) }
            ?? promptText.trimmingCharacters(in: .whitespaces)
        return truncate(firstLine, to: 80)
    }

    private static func truncate(_ string: String, to limit: Int) -> String {
        guard string.count > limit else { return string }
        return String(string.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }
}


// MARK: - Connectivity

/// App-wide online/offline signal. The processor uses it to resume work parked
/// while offline; views use it to show the "Pending upload" state.
@MainActor
final class ConnectivityMonitor: ObservableObject {
    static let shared = ConnectivityMonitor()

    @Published private(set) var isOnline = true
    /// Called on the main actor each time the device goes from offline to online.
    var onReconnect: (() -> Void)?

    private let monitor = NWPathMonitor()
    private var started = false
    private var hasObservedPath = false

    func start() {
        guard !started else { return }
        started = true
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor in
                guard let self else { return }
                let shouldResume = online && (!self.hasObservedPath || !self.isOnline)
                self.hasObservedPath = true
                self.isOnline = online
                if shouldResume { self.onReconnect?() }
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.konradgnat.luminalog.connectivity"))
    }

    /// True for errors that mean "no usable network right now" rather than a
    /// server or data problem. These park the entry as pending instead of failed.
    nonisolated static func isOffline(_ error: Error) -> Bool {
        if let unavailable = error as? JournalUnavailableError, unavailable.reason != .accountMissing { return true }
        if let apiError = error as? ProxyAPIError, case .httpError(let status, _) = apiError, [408, 429, 502, 503, 504].contains(status) { return true }
        var current: Error? = error
        while let e = current {
            let nsError = e as NSError
            if nsError.domain == FirestoreErrorDomain &&
                (nsError.code == FirestoreErrorCode.unavailable.rawValue || nsError.code == FirestoreErrorCode.deadlineExceeded.rawValue) {
                return true
            }
            if let url = e as? URLError {
                switch url.code {
                case .notConnectedToInternet, .networkConnectionLost, .timedOut,
                     .cannotFindHost, .cannotConnectToHost, .dataNotAllowed,
                     .internationalRoamingOff, .dnsLookupFailed:
                    return true
                default: break
                }
            }
            current = (e as NSError).userInfo[NSUnderlyingErrorKey] as? Error
        }
        return false
    }
}


/// Requests an OS-granted processing window with network access for entries
/// saved while the app is suspended. Foreground and path changes also resume
/// the same durable queue, since iOS chooses when to grant this window.
@MainActor
enum JournalUploadRefresh {
    static let identifier = "com.konradgnat.luminalog.journal.upload"
    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "journal-upload")

    static func register(services: AppServices) {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            Task { @MainActor in
                var completed = false
                func finish(_ success: Bool) {
                    guard !completed else { return }
                    completed = true
                    task.expirationHandler = nil
                    task.setTaskCompleted(success: success)
                }
                let operation = Task { @MainActor in
                    // Keep the next request durable if the process is suspended
                    // before auth/key bootstrap or before an upload finishes.
                    guard let uid = services.auth.currentUserId else {
                        finish(false)
                        return
                    }
                    let ids = services.drafts.all().filter {
                        $0.handedOff && $0.ownerUserId == uid
                    }.map(\.draftId)
                    guard !ids.isEmpty else { finish(true); return }
                    schedule()
                    // The app's session bootstrap may still be loading the key
                    // when iOS launches it in the background.
                    for _ in 0..<10 {
                        if services.keys.ownerID == uid, services.keys.currentDataKey != nil { break }
                        try? await Task.sleep(for: .seconds(1))
                        guard !Task.isCancelled else { return }
                    }
                    guard services.auth.currentUserId == uid,
                          services.keys.ownerID == uid, services.keys.currentDataKey != nil else {
                        finish(false)
                        return
                    }
                    await services.entryProcessor.resumePendingJobs()
                    for id in ids {
                        guard !Task.isCancelled else { return }
                        await services.entryProcessor.waitForCompletion(draftId: id)
                    }
                    let remaining = services.drafts.all().contains {
                        $0.handedOff && $0.ownerUserId == uid
                    }
                    if !remaining { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier) }
                    finish(!remaining)
                }
                task.expirationHandler = {
                    operation.cancel()
                    Task { @MainActor in finish(false) }
                }
            }
        }
    }

    static func schedule() {
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresNetworkConnectivity = true
        do { try BGTaskScheduler.shared.submit(request) }
        catch { logger.debug("Journal upload scheduling unavailable: \(error.localizedDescription, privacy: .public)") }
    }
}
