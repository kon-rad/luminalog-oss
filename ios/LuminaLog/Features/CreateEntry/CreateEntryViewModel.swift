import Combine
import Foundation
import OSLog
import UIKit

// MARK: - Dependencies

/// The services the Create flow needs. The save pipeline now runs in the
/// background `EntryProcessor`, so the view model only needs auth (to stamp the
/// draft), the speech transcriber (live dictation), and the processor to hand
/// the draft off to.
@MainActor
struct CreateEntryDependencies {
    let auth: AuthService
    let speech: SpeechTranscriber
    let entryProcessor: EntryProcessor
    let drafts: DraftStore

    init(auth: AuthService, speech: SpeechTranscriber, entryProcessor: EntryProcessor, drafts: DraftStore) {
        self.auth = auth
        self.speech = speech
        self.entryProcessor = entryProcessor
        self.drafts = drafts
    }

    init(services: AppServices) {
        self.init(
            auth: services.auth,
            speech: services.speech,
            entryProcessor: services.entryProcessor,
            drafts: services.drafts
        )
    }
}

// MARK: - View model

/// Drives the Create Journal Entry screen (design §5): editor text, live
/// dictation, staged attachments, and the save pipeline (spec §5.1).
@MainActor
final class CreateEntryViewModel: ObservableObject {

    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "create")

    enum DictationState: Equatable {
        case idle
        case listening
    }

    // MARK: Published state

    @Published var text = ""
    @Published var attachments = AttachmentSet()
    /// Placeholder tiles for media still being fetched/decoded: one id per
    /// in-flight photo. Shown as gray spinners until the real thumbnail lands.
    @Published private(set) var loadingPhotoIDs: [UUID] = []
    /// Whether a picked video is still being fetched/poster-generated.
    @Published private(set) var isLoadingVideo = false
    /// Inline notice from attachment processing.
    @Published var attachmentNotice: String?
    @Published private(set) var dictationState: DictationState = .idle
    @Published var showDictationDeniedAlert = false
    /// Flips true once the draft is handed to the background processor; the
    /// view dismisses on it. Upload/transcribe then continue without the UI.
    @Published private(set) var didSave = false

    /// A just-stopped recording whose segment merge is still running in the
    /// background. We show the audio chip IMMEDIATELY using the duration the
    /// recorder already measured, then swap in the real (playable) attachment
    /// when the merge lands. nil when nothing is being finalized.
    @Published private(set) var pendingRecordingDuration: TimeInterval?

    // MARK: Dependencies & identity

    var promptText: String?
    private(set) var startWithAudio = false

    private let deps: CreateEntryDependencies
    /// Stable id shared by the draft and its saved entry. Reused when resuming.
    let draftId: String
    /// When resuming, the originating draft's createdAt (preserves list order).
    private var resumedCreatedAt: Date?
    /// Attachment ids already copied into the durable draft media dir.
    private var persistedAttachmentIDs: Set<UUID> = []
    private var autosaveCancellable: AnyCancellable?

    /// Exposed for tests to await dictation-stream consumption.
    private(set) var dictationTask: Task<Void, Never>?
    /// Identifies the current dictation session so a finishing old session
    /// can never clobber the state/text of a newer one.
    private var dictationSessionId = UUID()

    init(request: CreateEntryRequest, dependencies: CreateEntryDependencies) {
        self.startWithAudio = request.startWithAudio
        let trimmedPrompt = request.promptText?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.promptText = (trimmedPrompt?.isEmpty ?? true) ? nil : trimmedPrompt
        self.deps = dependencies
        self.draftId = request.resumeDraftId ?? UUID().uuidString

        // Debounced autosave on text edits. Attachment intents persist eagerly.
        autosaveCancellable = $text
            .debounce(for: .seconds(0.7), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.persistDraftNow() }
    }

    // MARK: Derived state

    private var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True while an in-progress recording manifest is on disk for this draft
    /// (recording started but not yet merged/attached, including the active
    /// first segment, before any segment has been finalized).
    private var hasInProgressRecording: Bool {
        deps.drafts.load(draftId)?.recording != nil
    }

    var hasUnsavedContent: Bool {
        !trimmedText.isEmpty || !attachments.isEmpty || hasInProgressRecording
            || pendingRecordingDuration != nil
    }

    /// True while any picked media is still being fetched/decoded.
    var isLoadingMedia: Bool { !loadingPhotoIDs.isEmpty || isLoadingVideo }

    /// Whether the attachment strip has anything to show (resolved or loading).
    var hasVisibleAttachments: Bool {
        !attachments.isEmpty || isLoadingMedia || pendingRecordingDuration != nil
    }

    /// Save is blocked while media is loading so a not-yet-resolved item can't
    /// be dropped; it re-enables the instant the last load finishes.
    var canSave: Bool { hasUnsavedContent && !isLoadingMedia }

    var entryType: JournalType { attachments.entryType }

    // MARK: - Live dictation

    /// Starts a dictation session. Partial transcripts are *cumulative*, so
    /// each partial replaces the current session segment: we snapshot the
    /// editor text at session start (`base`) and set `text = base + partial`.
    func startDictation() async {
        guard dictationState == .idle else { return }
        // Capture base synchronously before any async suspension so the binding
        // always reads the current editor text, not a potentially stale snapshot.
        let base = dictationBase(from: text)
        guard await deps.speech.requestAuthorization() else {
            showDictationDeniedAlert = true
            return
        }
        let sessionId = UUID()
        dictationSessionId = sessionId
        dictationState = .listening
        let stream = deps.speech.startLiveTranscription()

        dictationTask = Task { [weak self] in
            var committed = base
            var lastPartial = ""
            do {
                for try await partial in stream {
                    guard let self,
                          self.dictationSessionId == sessionId,
                          self.dictationState == .listening
                    else { return }
                    // Detect Apple on-device mid-session reset (partial shrinks
                    // to <⅓ of previous without isFinal). Commit current text so
                    // the next partial appends rather than replaces.
                    if !lastPartial.isEmpty && partial.count < lastPartial.count / 3 {
                        let current = self.text
                        committed = current.isEmpty ? "" : (current.hasSuffix(" ") ? current : current + " ")
                    }
                    lastPartial = partial
                    self.text = committed + partial
                }
            } catch is SpeechTranscriberError {
                // Authorization/availability problems → point at Settings.
                self?.showDictationDeniedAlert = true
            } catch {
                Self.logger.error("Dictation stream failed: \(error)")
            }
            if let self, self.dictationSessionId == sessionId {
                self.dictationState = .idle
            }
        }
    }

    func stopDictation() {
        guard dictationState == .listening else { return }
        deps.speech.stopLiveTranscription()
        dictationState = .idle
    }

    func toggleDictation() async {
        if dictationState == .listening {
            stopDictation()
        } else {
            await startDictation()
        }
    }

    /// Editor text the session appends after: existing text plus a
    /// separating space when it doesn't already end in whitespace.
    private func dictationBase(from current: String) -> String {
        guard !current.isEmpty else { return "" }
        if let last = current.last, last.isWhitespace { return current }
        return current + " "
    }

    // MARK: - Attachment intents

    /// Video/audio attachments are backed by temp files this flow created
    /// (camera/library copies, recorder output), so removing or replacing an
    /// attachment deletes its backing file immediately.

    // MARK: Loading placeholders

    /// Stages `count` loading placeholders and returns their ids so the caller
    /// can resolve or drop each as its load completes (in selection order).
    func beginLoadingPhotos(count: Int) -> [UUID] {
        guard count > 0 else { return [] }
        let ids = (0..<count).map { _ in UUID() }
        loadingPhotoIDs.append(contentsOf: ids)
        return ids
    }

    /// Replaces a loading placeholder with its decoded photo.
    func resolveLoadingPhoto(id: UUID, photo: PhotoAttachment) {
        dropLoadingPhoto(id: id)
        addPhotos([photo])
    }

    /// Removes a loading placeholder whose item failed to load.
    func dropLoadingPhoto(id: UUID) {
        loadingPhotoIDs.removeAll { $0 == id }
    }

    func beginLoadingVideo() { isLoadingVideo = true }

    func endLoadingVideo() { isLoadingVideo = false }

    func canAttachVisualMedia(recorderActive: Bool) -> Bool {
        !recorderActive && pendingRecordingDuration == nil
    }

    func addPhotos(_ photos: [PhotoAttachment]) {
        guard !photos.isEmpty else { return }
        if let notice = attachments.addPhotos(photos) {
            attachmentNotice = notice
        }
        persistDraftNow()
    }

    func attachVideo(_ video: VideoAttachment) {
        let old = attachments.video?.url
        attachments.setVideo(video)
        if let old, old != video.url {
            deleteTempFile(at: old)
        }
        persistDraftNow()
    }

    /// Show the audio chip instantly on Stop, before the background segment
    /// merge finishes, using the duration the recorder already measured.
    func beginPendingRecording(durationSec: TimeInterval) {
        pendingRecordingDuration = durationSec
    }

    /// Clear the instant chip when the merge finished, failed, or was cancelled
    /// without producing an attached clip.
    func clearPendingRecording() {
        pendingRecordingDuration = nil
    }

    /// Appends a recording (or uploaded audio file) after the existing ones.
    /// Earlier recordings are never replaced.
    func attachAudio(_ audio: AudioAttachment) {
        guard !didSave else { return }
        pendingRecordingDuration = nil
        // The recording session has already committed this merged clip to disk.
        if deps.drafts.load(draftId)?.attachments.contains(where: { $0.id == audio.id }) == true,
           deps.drafts.mediaURL(draftId: draftId, fileName: "\(audio.id.uuidString).m4a") != nil {
            persistedAttachmentIDs.insert(audio.id)
        }
        attachments.addAudio(audio)
        persistDraftNow()
    }

    /// Attaches a recording finalized because a call / alarm / backgrounding cut
    /// it short. Same durable persistence as `attachAudio`, plus a confirmation
    /// notice so the user knows the partial was saved.
    func attachInterruptedAudio(_ audio: AudioAttachment) {
        attachAudio(audio)
        if attachments.audios.contains(where: { $0.id == audio.id }) {
            attachmentNotice = "Recording saved to your entry."
        }
    }

    func attachDocument(_ document: DocumentAttachment) {
        attachments.documents.append(document)
        persistDraftNow()
    }

    func removeDocument(id: UUID) {
        guard let document = attachments.documents.first(where: { $0.id == id }) else { return }
        attachments.documents.removeAll { $0.id == id }
        deleteTempFile(at: document.url)
        forgetPersistedMedia(id)
        persistDraftNow()
    }

    func removePhoto(id: UUID) {
        attachments.removePhoto(id: id)
        forgetPersistedMedia(id)
        persistDraftNow()
    }

    func removeVideo() {
        if let video = attachments.video {
            deleteTempFile(at: video.url)
            forgetPersistedMedia(video.id)
        }
        attachments.removeVideo()
        persistDraftNow()
    }

    /// Permanently deletes one recording. Only called after the user confirms
    /// the delete prompt.
    func removeAudio(id: UUID) {
        if let audio = attachments.audios.first(where: { $0.id == id }) {
            deleteTempFile(at: audio.url)
            forgetPersistedMedia(audio.id)
        }
        attachments.removeAudio(id: id)
        persistDraftNow()
    }

    /// Drops the durable draft-media copy of a confirmed-deleted attachment and
    /// forgets its id, so re-adding the same attachment persists it again.
    private func forgetPersistedMedia(_ id: UUID) {
        deps.drafts.removeMedia(draftId: draftId, attachmentId: id)
        persistedAttachmentIDs.remove(id)
    }

    /// Deletes the backing file of a picked video that was never attached
    /// (the user declined the replace confirmation).
    func discardUnattachedVideo(_ video: VideoAttachment) {
        deleteTempFile(at: video.url)
    }

    // MARK: - Temp file lifecycle

    /// Recordings a discard would delete: every attached clip, plus the one
    /// still merging or in progress (its segments live on disk until the merge
    /// lands). Non-zero triggers the extra confirmation on Discard.
    var recordingCount: Int {
        let inFlight = pendingRecordingDuration != nil || hasInProgressRecording
        return attachments.audios.count + (inFlight ? 1 : 0)
    }

    /// Deletes the backing files of still-attached video/audio. Called on
    /// cancel/discard only. On save the `EntryProcessor` takes ownership of
    /// the attachments and cleans their temp files up once uploaded.
    func cleanupTempFiles() {
        var urls: Set<URL> = []
        if let video = attachments.video { urls.insert(video.url) }
        for document in attachments.documents { urls.insert(document.url) }
        for audio in attachments.audios { urls.insert(audio.url) }
        for url in urls {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func deleteTempFile(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Draft persistence

    /// Hydrates state from a resumed draft: text, prompt, and attachments
    /// re-materialized from the durable media dir into fresh temp files (so the
    /// invariant "attachments reference temp files" holds for the save path).
    func loadResumedDraftIfNeeded() {
        guard let draft = deps.drafts.load(draftId) else { return }
        text = draft.text
        if let p = draft.promptText { promptText = p }
        resumedCreatedAt = draft.createdAt

        // Rebuild attachments via the shared hydrator so this path and the
        // `EntryProcessor` retry-rebuild never drift (temp-copy invariant + all).
        let hydrated = DraftMediaHydrator.hydrate(draft: draft, store: deps.drafts)
        attachments = hydrated.attachments
        attachments.handwritten = draft.handwritten
        persistedAttachmentIDs.formUnion(hydrated.hydratedDescriptorIds)
    }

    /// Binds a view-owned `RecordingSession` to this draft's id + store.
    func configureRecording(_ session: RecordingSession) {
        session.configure(draftId: draftId, drafts: deps.drafts)
    }

    /// Persists the current composition to the durable draft store. Copies any
    /// not-yet-persisted attachment bytes into the draft media dir. Prunes the
    /// draft when there is nothing worth keeping.
    @discardableResult
    func persistDraftNow() -> Bool {
        // Once saved, the entry is durable via the processor; never resurrect a draft.
        guard !didSave else { return false }
        guard hasUnsavedContent else {
            deps.drafts.pruneIfDisposable(draftId)
            return true
        }
        var descriptors: [DraftAttachment] = []
        var order = 0

        for photo in attachments.photos {
            let fileName = "\(photo.id.uuidString).jpg"
            if !persistedAttachmentIDs.contains(photo.id) {
                do { _ = try deps.drafts.saveMedia(draftId: draftId, fileName: fileName, data: photo.imageData) }
                catch { attachmentNotice = "Couldn't save the attachment on this device. Please try again."; return false }
                persistedAttachmentIDs.insert(photo.id)
            }
            descriptors.append(DraftAttachment(id: photo.id, kind: .photo, fileName: fileName,
                                               durationSec: nil, pixelWidth: photo.pixelWidth,
                                               pixelHeight: photo.pixelHeight, order: order))
            order += 1
        }
        if let video = attachments.video {
            let fileName = "\(video.id.uuidString).\(video.url.pathExtension.isEmpty ? "mov" : video.url.pathExtension)"
            if !persistedAttachmentIDs.contains(video.id) {
                do { _ = try deps.drafts.importMedia(draftId: draftId, fileName: fileName, from: video.url) }
                catch { attachmentNotice = "Couldn't save the attachment on this device. Please try again."; return false }
                persistedAttachmentIDs.insert(video.id)
            }
            descriptors.append(DraftAttachment(id: video.id, kind: .video, fileName: fileName,
                                               durationSec: video.durationSec, pixelWidth: nil,
                                               pixelHeight: nil, order: order))
            order += 1
        }
        for audio in attachments.audios {
            let fileName = "\(audio.id.uuidString).m4a"
            if !persistedAttachmentIDs.contains(audio.id) {
                do { _ = try deps.drafts.importMedia(draftId: draftId, fileName: fileName, from: audio.url) }
                catch { attachmentNotice = "Couldn't save the attachment on this device. Please try again."; return false }
                persistedAttachmentIDs.insert(audio.id)
            }
            descriptors.append(DraftAttachment(id: audio.id, kind: .audio, fileName: fileName, displayName: audio.displayName,
                                               durationSec: audio.durationSec, pixelWidth: nil,
                                               pixelHeight: nil, order: order))
            order += 1
        }

        for document in attachments.documents {
            let fileName = "\(document.id.uuidString).argodoc"
            if !persistedAttachmentIDs.contains(document.id) {
                do { _ = try deps.drafts.importMedia(draftId: draftId, fileName: fileName, from: document.url) }
                catch { attachmentNotice = "Couldn't save the document on this device."; return false }
                persistedAttachmentIDs.insert(document.id)
            }
            descriptors.append(DraftAttachment(id: document.id, kind: .document, fileName: fileName,
                                               displayName: document.name, order: order))
            order += 1
        }

        guard descriptors.allSatisfy({ deps.drafts.mediaURL(draftId: draftId, fileName: $0.fileName) != nil }) else {
            attachmentNotice = "An attachment could not be saved on this device. Please add it again."
            return false
        }
        let now = Date()
        let existingRecording = deps.drafts.load(draftId)?.recording
        let draft = DraftEntry(
            draftId: draftId,
            text: text,
            promptText: promptText,
            createdAtEpoch: (resumedCreatedAt ?? now).timeIntervalSince1970,
            updatedAtEpoch: now.timeIntervalSince1970,
            attachments: descriptors,
            handwritten: attachments.handwritten,
            recording: existingRecording
        )
        do { try deps.drafts.upsertDurably(draft); return true }
        catch { attachmentNotice = "Couldn't save this entry on this device. Please try again."; return false }
    }

    /// Explicit user discard: removes the draft + its durable media, and the
    /// still-attached temp files.
    func discardDraft() {
        autosaveCancellable = nil
        deps.drafts.delete(draftId)
        cleanupTempFiles()
    }

    /// Close-without-content path: prunes the draft only when there is nothing
    /// irreplaceable to keep. Unlike `discardDraft()` this is not a user
    /// decision, so it must never remove a recording.
    func pruneEmptyDraft() {
        autosaveCancellable = nil
        deps.drafts.pruneIfDisposable(draftId)
    }

    // MARK: - Save (hand off to the background processor)

    /// Checkpoint edits before leaving while the recording is still being merged.
    func prepareRecordingSave() -> String? {
        guard let owner = deps.auth.currentUserId else {
            attachmentNotice = "Your account is unavailable. Your draft is still on this device."
            return nil
        }
        stopDictation()
        guard persistDraftNow() else { return nil }
        autosaveCancellable = nil
        return owner
    }

    func save(expectedOwner: String? = nil) {
        guard canSave, !didSave else { return }
        guard pendingRecordingDuration == nil, !hasInProgressRecording else {
            attachmentNotice = "Finish the recording before saving."
            return
        }
        guard let userId = deps.auth.currentUserId, expectedOwner == nil || expectedOwner == userId else {
            attachmentNotice = "Your account is unavailable. Your draft is still on this device."
            return
        }

        stopDictation()
        autosaveCancellable = nil
        // Use the same timestamp for the locally displayed and synced entry.
        let createdAt = resumedCreatedAt ?? Date()
        resumedCreatedAt = createdAt
        let job = EntryProcessingJob(
            draftId: draftId,
            userId: userId,
            promptText: promptText,
            attachments: attachments,
            text: text,
            createdAt: createdAt
        )
        // Do not enqueue until all media and the account-bound handoff
        // manifest are durable. A failed write leaves the draft available for retry.
        guard persistDraftNow(), var draft = deps.drafts.load(draftId) else { return }
        draft.handedOff = true
        draft.ownerUserId = userId
        do { try deps.drafts.upsertDurably(draft) }
        catch { attachmentNotice = "Couldn't save this entry on this device. Please try again."; return }
        deps.entryProcessor.enqueue(job)
        Analytics.capture(.entryCreated(kind: analyticsKind))
        didSave = true
    }

    /// Maps the draft's `JournalType` onto the closed analytics `EntryKind`.
    ///
    /// Note `.image` becomes `photo`: the analytics taxonomy was agreed as
    /// text/voice/video/photo, and the two vocabularies are kept separate on
    /// purpose so renaming a domain case never silently renames an event
    /// property that a dashboard groups by.
    private var analyticsKind: AnalyticsEvent.EntryKind {
        switch entryType {
        case .voice: return .voice
        case .video: return .video
        case .image, .hand: return .photo
        case .text: return .text
        }
    }
}
