import XCTest
import FirebaseFirestore
@testable import LuminaLog

/// Verifies the rewritten `retry`: with no in-session job and no durable upload
/// record, it rebuilds the whole job from the durable draft and drives it to
/// `.ready` — the core fix for "Try again does nothing" after a relaunch.
@MainActor
final class EntryProcessorDraftRetryTests: XCTestCase {

    // MARK: Spies

    private final class SpyAI: AIService {
        private(set) var transcribedIds: [String] = []
        func generateSummary(journalId: String) async throws -> AIGeneration { AIGeneration(text: "", model: "") }
        func generateInsights(journalId: String) async throws -> AIGeneration { AIGeneration(text: "", model: "") }
        func generatePrompts(journalId: String) async throws -> [String] { [] }
        func dailyPrompt() async throws -> [DailyPromptItem] { [] }
        func streamChatReply(chatId: String, message: String) -> AsyncThrowingStream<String, Error> {
            AsyncThrowingStream { $0.finish() }
        }
        func requestIndex(journalId: String) async {}
        func deleteEntry(journalId: String) async throws {}
        func transcribeJournal(journalId: String) async { transcribedIds.append(journalId) }
        func transcribeClip(audio: Data, contentType: String) async throws -> String { "" }
        func relatedEntries(journalId: String, limit: Int) async throws -> [RelatedEntry] { [] }
        func journalGraph() async throws -> JournalGraph { JournalGraph(nodes: [], links: []) }
        func generateDailyReport(date: String?, force: Bool) async throws -> DailyInsightsReport { throw URLError(.cancelled) }
    }
    private final class SpyProfiles: ProfileRepository {
        func profile() -> AsyncStream<UserProfile?> { AsyncStream { $0.yield(nil) } }
        func update(_ profile: UserProfile) async throws {}
        func ensureUserDocument(displayName: String?, email: String?, photoURL: URL?) async throws -> Bool { false }
        func mergeOnboardingDraft(_ draft: [String: String], overwriteExisting: Bool) async throws {}
        func addTotalWords(delta: Int) async throws {}
        func reconcileDailyGoal(todayTotal: Int, now: Date) async throws {}
        func recordMediaUploaded(kind: MediaKind, bytes: Int) async throws {}
        func recordTimeSpent(minutes: Int) async throws {}
        func recordPromptAnswered() async throws {}
    }
    /// Yields the current stored entry on `entry(id:)` so `firstEntry` works.
    private final class SpyJournals: JournalRepository {
        var store: [JournalEntry] = []
        var saveError: Error?
        var firestoreUnavailable = false
        func recentEntries(limit: Int) -> AsyncStream<[JournalEntry]> { AsyncStream { $0.finish() } }
        func entries(after: Date?, limit: Int) async throws -> [JournalEntry] { store }
        func entriesToday(timezone: TimeZone) -> AsyncStream<[JournalEntry]> { AsyncStream { $0.finish() } }
        func fetchAllEntries() async throws -> [JournalEntry] { store }
        func entry(id: String) -> AsyncStream<JournalEntry?> {
            AsyncStream { cont in cont.yield(store.first { $0.id == id }); cont.finish() }
        }
        func save(_ entry: JournalEntry) async throws {
            if let saveError { throw saveError }
            if firestoreUnavailable { throw NSError(domain: FirestoreErrorDomain, code: FirestoreErrorCode.unavailable.rawValue) }
            if let i = store.firstIndex(where: { $0.id == entry.id }) { store[i] = entry } else { store.append(entry) }
        }
        func updateAIFields(id: String, title: String?, summary: AIGeneration?, insights: AIGeneration?, prompts: AIPrompts?) async throws {}
        func updateCognitiveMap(id: String, map: CognitiveMapGeneration) async throws {}
        func updateContent(id: String, content: String, wordCount: Int, contentEditedAt: Date, appendedMedia: [MediaItem]) async throws {}
        func applyEntryEdit(id: String, title: String, content: String, wordCount: Int, contentEditedAt: Date?, edit: EditRecord) async throws {}
        func delete(id: String) async throws { store.removeAll { $0.id == id } }
        func setExcludeFromShare(entryId: String, value: Bool) async throws {}
        func countEntries(on date: Date, excluding draftId: String) async throws -> Int { 0 }
    }
    private final class SpyMedia: MediaUploader {
        private(set) var payloads: [String: Data] = [:]
        func upload(fileURL: URL, kind: MediaKind, journalId: String) async throws -> MediaItem {
            payloads[journalId] = try Data(contentsOf: fileURL)
            return MediaItem(s3Key: "spy/key", kind: kind)
        }
        func prepareUpload(fileURL: URL, kind: MediaKind, journalId: String) async throws -> PreparedUpload {
            payloads[journalId] = try Data(contentsOf: fileURL)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try? Data([0,1,2]).write(to: url)
            return PreparedUpload(encryptedFileURL: url, s3Key: "spy/\(UUID().uuidString)", mediaItem: MediaItem(s3Key: "spy/key", kind: kind))
        }
        func presignUpload(s3Key: String?, kind: MediaKind, ext: String, bytes: Int, journalId: String) async throws -> (s3Key: String, url: URL) { (s3Key ?? "spy/key", URL(string: "https://signed/put")!) }
        func viewURL(for s3Key: String) async throws -> URL { URL(fileURLWithPath: "/dev/null") }
        func localFileURL(for s3Key: String) async throws -> URL { URL(fileURLWithPath: "/dev/null") }
    }
    private final class ParkingProcessor: EntryProcessor {
        func enqueue(_ job: EntryProcessingJob) {}
        func retry(draftId: String) {}
        func resumePendingJobs() async {}
        func sweepStuckEntries() async {}
    }

    private final class CountingTransport: UploadTransport {
        private(set) var calls = 0
        func put(file: URL, to url: URL) async -> Int { calls += 1; return 200 }
    }

    private func tempDir() -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    private func makeProcessor(journals: SpyJournals, drafts: DraftStore, ai: SpyAI, transport: CountingTransport,
                               auth: AuthService? = nil, media: SpyMedia? = nil,
                               journal: UploadJournal? = nil)
        -> BackgroundEntryProcessor {
        let profiles = SpyProfiles()
        let uploadJournal = journal ?? UploadJournal(directory: tempDir())
        let finalizer = EntryFinalizer(journals: journals, profiles: profiles, ai: ai, drafts: drafts)
        let uploadManager = UploadManager(
            journal: uploadJournal, transport: transport,
            presign: { _ in URL(string: "https://signed/put")! },
            onFinalize: { pending in await finalizer.finalize(pending) },
            onPermanentFailure: { _ in }, maxAttempts: 5, backoff: { _ in 0 })
        return BackgroundEntryProcessor(dependencies: BackgroundEntryProcessor.Dependencies(
            journals: journals, profiles: profiles, ai: ai, auth: auth, media: media ?? SpyMedia(), ocr: MockOCRService(),
            transcoder: VideoTranscoder(), journal: uploadJournal, uploadManager: uploadManager,
            finalizer: finalizer, drafts: drafts))
    }

    func testRetryRebuildsTextEntryFromDraftAfterRelaunch() async throws {
        let journals = SpyJournals()
        let ai = SpyAI()
        let transport = CountingTransport()
        let drafts = DraftStore(directory: tempDir())
        let draftId = UUID().uuidString

        // A failed entry (as left by a previous launch) + its retained handed-off draft.
        try await journals.save(JournalEntry(id: draftId, userId: "u1", type: .text,
            title: "t", createdAt: Date(), content: "hello", media: [],
            transcriptStatus: nil, processingStatus: .failed, wordCount: 1))
        var draft = DraftEntry(draftId: draftId, text: "hello", promptText: nil,
            createdAtEpoch: Date().timeIntervalSince1970, updatedAtEpoch: Date().timeIntervalSince1970,
            attachments: [])
        draft.handedOff = true
        drafts.upsert(draft)

        let processor = makeProcessor(journals: journals, drafts: drafts, ai: ai, transport: transport)
        XCTAssertFalse(processor.hasPendingJob(draftId: draftId))   // no in-session job

        processor.retry(draftId: draftId)
        await processor.task(for: draftId)?.value

        XCTAssertEqual(journals.store.first(where: { $0.id == draftId })?.processingStatus, .ready,
                       "rebuild must drive the entry to .ready")
        XCTAssertNil(drafts.load(draftId), "draft deleted after successful rebuild")
    }

    func testMissingHandwrittenPageShowsErrorAndKeepsDraft() async throws {
        let journals = SpyJournals()
        let drafts = DraftStore(directory: tempDir())
        let id = UUID().uuidString
        try await journals.save(JournalEntry(id: id, userId: "u1", type: .hand,
            title: "t", processingStatus: .failed))
        var draft = DraftEntry(draftId: id, text: "", promptText: nil,
            createdAtEpoch: Date().timeIntervalSince1970, updatedAtEpoch: Date().timeIntervalSince1970,
            attachments: [DraftAttachment(id: UUID(), kind: .photo, fileName: "missing.jpg", order: 0)])
        draft.handwritten = true
        draft.handedOff = true
        drafts.upsert(draft)
        let processor = makeProcessor(journals: journals, drafts: drafts, ai: SpyAI(), transport: CountingTransport())
        processor.retry(draftId: id)
        await processor.task(for: id)?.value
        XCTAssertEqual(journals.store.first?.processingStatus, .failed)
        XCTAssertTrue(journals.store.first?.processingError?.contains("attachment is unavailable") == true)
        XCTAssertNotNil(drafts.load(id))
    }

    func testRetryNoOpsWhenNoEntryAndNoSources() async throws {
        let journals = SpyJournals()   // empty
        let ai = SpyAI()
        let processor = makeProcessor(journals: journals, drafts: DraftStore(directory: tempDir()),
                                      ai: ai, transport: CountingTransport())
        processor.retry(draftId: "missing")
        await processor.task(for: "missing")?.value
        XCTAssertTrue(journals.store.isEmpty)   // nothing created; safe no-op
    }

    /// An entry that was saved while offline never reached the server, so there
    /// is no saved entry to recover identity from. Retry must still create it.
    func testRetryCreatesEntryWhenOfflineSaveNeverWroteOne() async throws {
        let journals = SpyJournals()   // no saved entry
        let drafts = DraftStore(directory: tempDir())
        let draftId = UUID().uuidString
        var draft = DraftEntry(draftId: draftId, text: "offline note", promptText: nil,
            createdAtEpoch: Date().timeIntervalSince1970, updatedAtEpoch: Date().timeIntervalSince1970,
            attachments: [])
        draft.handedOff = true
        draft.ownerUserId = MockData.userId
        drafts.upsert(draft)

        let processor = makeProcessor(journals: journals, drafts: drafts, ai: SpyAI(),
                                      transport: CountingTransport(), auth: MockAuthService(signedIn: true))
        processor.retry(draftId: draftId)
        await processor.task(for: draftId)?.value

        let saved = journals.store.first(where: { $0.id == draftId })
        XCTAssertEqual(saved?.processingStatus, .ready)
        XCTAssertEqual(saved?.userId, MockData.userId)
    }

    func testAudioRetriesAfterFirestoreTransactionUnavailable() async throws {
        let journals = SpyJournals()
        journals.firestoreUnavailable = true
        let transport = CountingTransport()
        let processor = makeProcessor(journals: journals, drafts: DraftStore(directory: tempDir()),
                                      ai: SpyAI(), transport: transport, auth: MockAuthService(signedIn: true))
        let audio = tempDir().appendingPathComponent("fixture.m4a")
        try Data([1, 2, 3]).write(to: audio)
        var attachments = AttachmentSet()
        attachments.addAudio(AudioAttachment(url: audio, durationSec: 3))
        let id = UUID().uuidString
        processor.enqueue(EntryProcessingJob(draftId: id, userId: MockData.userId, promptText: nil,
            attachments: attachments, text: "", createdAt: Date()))
        await processor.task(for: id)?.value
        XCTAssertTrue(processor.isWaitingForNetwork(draftId: id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertEqual(transport.calls, 0)
        journals.firestoreUnavailable = false
        await processor.resumeAfterReconnect()
        await processor.task(for: id)?.value
        XCTAssertGreaterThan(transport.calls, 0)
        XCTAssertFalse(processor.isWaitingForNetwork(draftId: id))
    }

    func testLaunchResumesMultipleOfflineMediaEntries() async throws {
        let journals = SpyJournals()
        let drafts = DraftStore(directory: tempDir())
        let transport = CountingTransport()
        let auth = MockAuthService(signedIn: true)
        let parking = ParkingProcessor()
        var ids: [String] = []
        for index in 0..<3 {
            let vm = CreateEntryViewModel(request: CreateEntryRequest(), dependencies:
                CreateEntryDependencies(auth: auth, speech: MockSpeechTranscriber(), entryProcessor: parking, drafts: drafts))
            vm.text = "offline note"
            if index == 0 {
                vm.addPhotos([PhotoAttachment(imageData: Data([1, 2, 3]))])
            } else {
                let url = tempDir().appendingPathComponent(index == 1 ? "clip.m4a" : "clip.mov")
                try Data([1, 2, 3]).write(to: url)
                if index == 1 { vm.attachAudio(AudioAttachment(url: url, durationSec: 5)) }
                else { vm.attachVideo(VideoAttachment(url: url, durationSec: 5)) }
            }
            vm.save()
            XCTAssertTrue(vm.didSave)
            ids.append(vm.draftId)
        }
        // A fresh store models process termination and relaunch.
        let relaunchedDrafts = DraftStore(directory: drafts.mediaRoot.deletingLastPathComponent())
        let media = SpyMedia()
        let processor = makeProcessor(journals: journals, drafts: relaunchedDrafts, ai: SpyAI(),
                                      transport: transport, auth: auth, media: media)
        await processor.resumePendingJobs()
        for id in ids { await processor.waitForCompletion(draftId: id) }
        XCTAssertEqual(Set(journals.store.map(\.id)), Set(ids))
        for id in ids { XCTAssertEqual(media.payloads[id], Data([1, 2, 3])) }
        XCTAssertTrue(journals.store.allSatisfy { $0.processingStatus == .ready && !$0.media.isEmpty })
        XCTAssertTrue(ids.allSatisfy { relaunchedDrafts.load($0) == nil })
    }

    func testMissingStagedCiphertextRebuildsFromRetainedOriginal() async throws {
        let journals = SpyJournals()
        let drafts = DraftStore(directory: tempDir())
        let uploadJournal = UploadJournal(directory: tempDir())
        let id = "recover-original"
        let attachment = DraftAttachment(id: UUID(), kind: .audio, fileName: "audio.m4a",
                                         durationSec: 5, pixelWidth: nil, pixelHeight: nil, order: 0)
        try drafts.saveMedia(draftId: id, fileName: attachment.fileName, data: Data([1, 2, 3]))
        var draft = DraftEntry(draftId: id, text: "note", promptText: nil,
                               createdAtEpoch: 100, updatedAtEpoch: 100, attachments: [attachment])
        draft.handedOff = true
        draft.ownerUserId = MockData.userId
        drafts.upsert(draft)
        let missing = tempDir().appendingPathComponent("missing").path
        let pending = PendingEntry(draftId: id, userId: MockData.userId, type: .voice,
                                   title: "t", content: "note", wordCount: 1,
                                   transcriptStatus: .processing, createdAtEpoch: 100, promptText: nil,
                                   uploads: [PendingUpload(attachmentId: attachment.id, kind: .audio,
                                       journalId: id, s3Key: "key", encryptedPath: missing,
                                       durationSec: 5, width: nil, height: nil, thumbnailS3Key: nil)])
        try uploadJournal.upsert(pending)
        let media = SpyMedia()
        let processor = makeProcessor(journals: journals, drafts: drafts, ai: SpyAI(),
                                      transport: CountingTransport(), auth: MockAuthService(signedIn: true),
                                      media: media, journal: uploadJournal)
        await processor.resumePendingJobs()
        await processor.waitForCompletion(draftId: id)
        XCTAssertEqual(media.payloads[id], Data([1, 2, 3]))
        XCTAssertEqual(journals.store.first(where: { $0.id == id })?.processingStatus, .ready)
        XCTAssertNil(drafts.load(id))
    }

    func testLaunchDoesNotUploadAnotherAccountsDraft() async {
        let journals = SpyJournals()
        let drafts = DraftStore(directory: tempDir())
        var draft = DraftEntry(draftId: "other", text: "note", promptText: nil,
                               createdAtEpoch: 100, updatedAtEpoch: 100, attachments: [])
        draft.handedOff = true
        draft.ownerUserId = "another-account"
        drafts.upsert(draft)
        let processor = makeProcessor(journals: journals, drafts: drafts, ai: SpyAI(),
                                      transport: CountingTransport(), auth: MockAuthService(signedIn: true))
        await processor.resumePendingJobs()
        await processor.waitForCompletion(draftId: "other")
        XCTAssertTrue(journals.store.isEmpty)
        XCTAssertNotNil(drafts.load("other"))
    }

    func testMissingQueuedMediaIsNotSavedAsAnIncompleteEntry() async {
        let journals = SpyJournals()
        let drafts = DraftStore(directory: tempDir())
        let attachment = DraftAttachment(id: UUID(), kind: .audio, fileName: "missing.m4a",
                                         durationSec: 30, pixelWidth: nil, pixelHeight: nil, order: 0)
        var draft = DraftEntry(draftId: "missing-media", text: "note", promptText: nil,
                               createdAtEpoch: 100, updatedAtEpoch: 100, attachments: [attachment])
        draft.handedOff = true
        draft.ownerUserId = MockData.userId
        drafts.upsert(draft)
        let processor = makeProcessor(journals: journals, drafts: drafts, ai: SpyAI(),
                                      transport: CountingTransport(), auth: MockAuthService(signedIn: true))
        await processor.resumePendingJobs()
        await processor.waitForCompletion(draftId: draft.draftId)
        XCTAssertTrue(journals.store.isEmpty)
        XCTAssertNotNil(drafts.load(draft.draftId))
    }

    func testEntryParkedUntilAccountKeyIsAvailableThenResumes() async throws {
        let journals = SpyJournals()
        journals.saveError = CryptoUnavailableError.keyNotLoaded
        let drafts = DraftStore(directory: tempDir())
        let auth = MockAuthService(signedIn: true)
        let processor = makeProcessor(journals: journals, drafts: drafts, ai: SpyAI(),
                                      transport: CountingTransport(), auth: auth)
        let vm = CreateEntryViewModel(request: CreateEntryRequest(), dependencies:
            CreateEntryDependencies(auth: auth, speech: MockSpeechTranscriber(), entryProcessor: processor, drafts: drafts))
        vm.addPhotos([PhotoAttachment(imageData: Data([1, 2, 3]))])
        vm.save()
        await processor.waitForCompletion(draftId: vm.draftId)
        XCTAssertTrue(processor.isWaitingForNetwork(draftId: vm.draftId))
        XCTAssertNotNil(drafts.load(vm.draftId))
        journals.saveError = nil
        await processor.resumePendingJobs()
        await processor.waitForCompletion(draftId: vm.draftId)
        XCTAssertEqual(journals.store.first(where: { $0.id == vm.draftId })?.processingStatus, .ready)
        XCTAssertNil(drafts.load(vm.draftId))
    }

    func testLegacyDraftWithoutProvenOwnerRemainsOnDevice() async {
        let journals = SpyJournals()
        let drafts = DraftStore(directory: tempDir())
        var draft = DraftEntry(draftId: "legacy", text: "note", promptText: nil,
                               createdAtEpoch: 100, updatedAtEpoch: 100, attachments: [])
        draft.handedOff = true
        drafts.upsert(draft)
        let processor = makeProcessor(journals: journals, drafts: drafts, ai: SpyAI(),
                                      transport: CountingTransport(), auth: MockAuthService(signedIn: true))
        await processor.resumePendingJobs()
        await processor.waitForCompletion(draftId: draft.draftId)
        XCTAssertTrue(journals.store.isEmpty)
        XCTAssertNotNil(drafts.load(draft.draftId))
    }

    func testSavedLocalDraftProjectsAllFiveEntryTypes() throws {
        let cases: [(DraftAttachment.Kind?, Bool, JournalType)] = [
            (nil, false, .text), (.audio, false, .voice), (.video, false, .video),
            (.photo, false, .image), (.photo, true, .hand)
        ]
        for (kind, handwritten, type) in cases {
            let attachments = kind.map {
                [DraftAttachment(id: UUID(), kind: $0, fileName: "fixture",
                                 durationSec: nil, pixelWidth: nil, pixelHeight: nil, order: 0)]
            } ?? []
            var draft = DraftEntry(draftId: UUID().uuidString, text: "Offline note",
                promptText: nil, createdAtEpoch: 100, updatedAtEpoch: 200,
                attachments: attachments, handwritten: handwritten)
            XCTAssertNil(draft.savedEntry)
            draft.handedOff = true
            XCTAssertNil(draft.savedEntry)
            draft.ownerUserId = MockData.userId
            let entry = try XCTUnwrap(draft.savedEntry)
            XCTAssertEqual(entry.id, draft.draftId)
            XCTAssertEqual(entry.userId, MockData.userId)
            XCTAssertEqual(entry.type, type)
            XCTAssertEqual(entry.createdAt, draft.createdAt)
            XCTAssertEqual(entry.content, draft.text)
            XCTAssertNil(entry.statusBadgeText)
        }
    }

    func testOfflineErrorsAreClassified() {
        XCTAssertTrue(ConnectivityMonitor.isOffline(JournalUnavailableError(reason: .unreachable)))
        XCTAssertFalse(ConnectivityMonitor.isOffline(JournalUnavailableError(reason: .accountMissing)))
        XCTAssertTrue(ConnectivityMonitor.isOffline(ProxyAPIError.httpError(statusCode: 503, body: "")))
        XCTAssertTrue(ConnectivityMonitor.isOffline(URLError(.notConnectedToInternet)))
        XCTAssertTrue(ConnectivityMonitor.isOffline(URLError(.networkConnectionLost)))
        XCTAssertFalse(ConnectivityMonitor.isOffline(URLError(.badServerResponse)))
        XCTAssertTrue(ConnectivityMonitor.isOffline(NSError(domain: FirestoreErrorDomain, code: FirestoreErrorCode.unavailable.rawValue)))
        XCTAssertTrue(ConnectivityMonitor.isOffline(NSError(domain: FirestoreErrorDomain, code: FirestoreErrorCode.deadlineExceeded.rawValue)))
        XCTAssertFalse(ConnectivityMonitor.isOffline(NSError(domain: FirestoreErrorDomain, code: FirestoreErrorCode.permissionDenied.rawValue)))
    }
}
