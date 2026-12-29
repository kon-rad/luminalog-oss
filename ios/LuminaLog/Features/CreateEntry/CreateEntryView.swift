import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Create Journal Entry (design §5): big serif editor with live dictation,
/// optional prompt banner, media capture row, and the save pipeline.
struct CreateEntryView: View {

    @Environment(\.dismiss) private var dismiss

    @StateObject private var viewModel: CreateEntryViewModel
    @StateObject private var recorder = RecordingSession()

    var onSaveFinished: (Bool) -> Void = { _ in }
    @State private var finishingSave = false
    @State private var recordingAttachment: Task<Bool, Never>?

    // Local presentation state.
    @State private var startingRecording = false
    @State private var isRecorderPresented = false
    @State private var showCloseDialog = false
    @State private var isDiscarding = false
    @State private var showPhotoSourceDialog = false
    @State private var showVideoSourceDialog = false
    @State private var showPhotoCamera = false
    @State private var showVideoCamera = false
    @State private var showPhotoLibrary = false
    @State private var showVideoLibrary = false
    @State private var photoPickerItems: [PhotosPickerItem] = []
    @State private var videoPickerItem: PhotosPickerItem?
    @State private var pendingVideo: VideoAttachment?
    /// Set when the user taps the X on an audio or video chip, or Discard on a
    /// draft holding recordings. Non-nil presents the delete confirmation; the
    /// removal only runs on confirm.
    @State private var pendingDeletion: RecordingDeletionPrompt?
    @State private var importing = false
    @State private var showUploadPicker = false
    @FocusState private var editorFocused: Bool

    init(request: CreateEntryRequest, services: AppServices, onSaveFinished: @escaping (Bool) -> Void = { _ in }) {
        self.init(
            viewModel: CreateEntryViewModel(
                request: request,
                dependencies: CreateEntryDependencies(services: services)
            ),
            onSaveFinished: onSaveFinished
        )
    }

    /// Internal init for previews/tests that pre-seed the view model.
    init(viewModel: CreateEntryViewModel, onSaveFinished: @escaping (Bool) -> Void = { _ in }) {
        _viewModel = StateObject(wrappedValue: viewModel)
        self.onSaveFinished = onSaveFinished
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.appBackground
                .ignoresSafeArea()

            VStack(spacing: 0) {
                header
                if importing { ProgressView("Adding files…") }
                if let prompt = viewModel.promptText {
                    promptBanner(prompt)
                }
                if let notice = viewModel.attachmentNotice {
                    noticeBanner(notice)
                }
                editor
            }
            .frame(maxWidth: 640)

        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bottomBar.frame(maxWidth: 640)
        }
        .disabled(isRecorderPresented || startingRecording || finishingSave)
        .accessibilityHidden(isRecorderPresented)
        .overlay {
            if isRecorderPresented {
                RecordingOverlayView(recorder: recorder, onStop: stopAndAttach)
            }
        }
        .statusBarHidden(isRecorderPresented)
        .onChange(of: recorder.state) { _, state in
            guard isRecorderPresented else { return }
            if state == .paused(.failure) || state == .paused(.interruption) {
                stopAndAttach()
            }
        }
        .task {
            viewModel.configureRecording(recorder)
            viewModel.loadResumedDraftIfNeeded()
            if viewModel.startWithAudio {
                startRecording()
            } else if viewModel.promptText != nil {
                // Let the presented editor mount before asking iOS for the keyboard.
                await Task.yield()
                if !Task.isCancelled { editorFocused = true }
            }
        }
        .onDisappear {
            guard !finishingSave else { return }
            if isDiscarding {
                recorder.cancel()                 // explicit discard → drop segments
            } else {
                if recorder.isActive { recorder.pause(reason: .manual) }  // keep for recovery
                viewModel.persistDraftNow()
            }
            viewModel.stopDictation()
        }
        .interactiveDismissDisabled(importing)
        .modifier(CreateEntryPickersModifier(
            showPhotoCamera: $showPhotoCamera,
            showVideoCamera: $showVideoCamera,
            showPhotoLibrary: $showPhotoLibrary,
            showVideoLibrary: $showVideoLibrary,
            photoPickerItems: $photoPickerItems,
            videoPickerItem: $videoPickerItem,
            remainingPhotoSlots: AttachmentSet.maxPhotos - viewModel.attachments.photos.count,
            onPhotosData: { addPickedPhotos($0) },
            onVideoURL: { handlePickedVideo(url: $0) },
            showUploadPicker: $showUploadPicker,
            onPickedFile: { handlePickedFile($0) }
        ))
        .onChange(of: photoPickerItems) { _, items in
            guard !items.isEmpty else { return }
            photoPickerItems = []
            Task { await loadLibraryPhotos(items) }
        }
        .onChange(of: videoPickerItem) { _, item in
            guard let item else { return }
            videoPickerItem = nil
            Task { await loadLibraryVideo(item) }
        }
        .confirmationDialog("Close this entry?", isPresented: $showCloseDialog, titleVisibility: .visible) {
            Button("Keep as Draft") {
                viewModel.persistDraftNow()
                dismiss()
            }
            Button("Discard", role: .destructive) {
                let recordings = viewModel.recordingCount
                if recordings > 0 {
                    // Recordings have no other copy: make the user confirm again,
                    // naming what will be lost.
                    pendingDeletion = .discardDraft(recordingCount: recordings)
                } else {
                    discardAndDismiss()
                }
            }
            Button("Keep Editing", role: .cancel) {}
        } message: {
            Text("Your draft is saved automatically, keep it on the home screen, or discard it.")
        }
        .confirmationDialog("Add Photos", isPresented: $showPhotoSourceDialog, titleVisibility: .visible) {
            if CameraPicker.isCameraAvailable {
                Button("Take Photo") { showPhotoCamera = true }
            }
            Button("Choose from Library") { showPhotoLibrary = true }
        } message: {
            if !CameraPicker.isCameraAvailable {
                Text("Camera isn't available on this device.")
            }
        }
        .confirmationDialog("Add a Video", isPresented: $showVideoSourceDialog, titleVisibility: .visible) {
            if CameraPicker.isCameraAvailable {
                Button("Record Video") { showVideoCamera = true }
            }
            Button("Choose from Library") { showVideoLibrary = true }
        } message: {
            if !CameraPicker.isCameraAvailable {
                Text("Camera isn't available on this device.")
            }
        }
        .alert("Replace the attached video?", isPresented: replaceVideoAlertBinding) {
            Button("Replace", role: .destructive) {
                if let pendingVideo { viewModel.attachVideo(pendingVideo) }
                pendingVideo = nil
            }
            Button("Cancel", role: .cancel) {
                if let pendingVideo {
                    viewModel.discardUnattachedVideo(pendingVideo)
                }
                pendingVideo = nil
            }
        } message: {
            Text("Your other attachments will stay in this entry.")
        }
        .alert("Microphone & Speech Access Needed", isPresented: dictationDeniedBinding) {
            Button("Open Settings") { openSettings() }
            Button("Not Now", role: .cancel) {}
        } message: {
            Text("Enable Microphone and Speech Recognition for Argo in Settings to use dictation.")
        }
        .alert("Microphone Access Needed", isPresented: $recorder.permissionDenied) {
            Button("Open Settings") { openSettings() }
            Button("Not Now", role: .cancel) {}
        } message: {
            Text("Enable Microphone access for Argo in Settings to record voice entries.")
        }
        .alert(item: $pendingDeletion) { prompt in
            Alert(
                title: Text(prompt.title),
                message: Text(prompt.message),
                primaryButton: .destructive(Text(prompt.confirmLabel)) {
                    performPendingDeletion(prompt)
                },
                secondaryButton: .cancel(Text("Cancel"))
            )
        }
    }

    // MARK: - Header

    private var header: some View {
        ZStack {
            Text("Journal Entry")
                .font(.sectionHeader)
                .foregroundStyle(Color.textPrimary)

            HStack {
                Button {
                    if viewModel.hasUnsavedContent {
                        showCloseDialog = true
                    } else {
                        isDiscarding = true
                        viewModel.pruneEmptyDraft()   // nothing to keep, but never drop a recording
                        dismiss()
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.textSecondary)
                        .frame(width: 38, height: 38)
                        .background(Circle().fill(Color.secondaryBackground))
                }
                .argoPlainButton()
                .disabled(importing)
                .accessibilityLabel("Cancel")

                Spacer()

                Button(action: saveEntry) {
                    Text("Save")
                        .font(.uiBody.weight(.semibold))
                        .foregroundStyle(Color.onAccent)
                        .frame(minWidth: 72, minHeight: 38)
                        .background(
                            RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous).fill(
                                Color.accentWarm.opacity(saveDisabled ? 0.4 : 1)
                            )
                        )
                }
                .argoPlainButton()
                .disabled(saveDisabled)
                .accessibilityLabel("Save entry")
            }
        }
        .padding(.horizontal, Spacing.m)
        .padding(.vertical, Spacing.s)
    }

    private func saveEntry() {
        guard !saveDisabled else { return }
        if let recordingAttachment, recorder.isMerging || viewModel.pendingRecordingDuration != nil {
            guard let owner = viewModel.prepareRecordingSave() else { return }
            finishingSave = true
            dismiss()
            // Retain the editor model through the same merge started by Stop.
            Task { @MainActor [viewModel, onSaveFinished] in
                if await recordingAttachment.value {
                    viewModel.save(expectedOwner: owner)
                }
                onSaveFinished(viewModel.didSave)
            }
        } else {
            viewModel.save()
            guard viewModel.didSave else { return }
            finishingSave = true
            dismiss()
            onSaveFinished(true)
        }
    }

    private var saveDisabled: Bool {
        // `isActive` (recording OR paused), not just `isRecording`: a paused
        // recording still has unmerged segments on disk. Saving would delete the
        // draft media dir and lose them: the user must Stop (merge) first.
        finishingSave || startingRecording || importing || !viewModel.canSave || recorder.isActive
    }

    // MARK: - Banners

    /// Serif quote banner for the prompt being answered (it becomes the
    /// entry title on save; the content stays pure).
    private func promptBanner(_ prompt: String) -> some View {
        HStack(alignment: .top, spacing: Spacing.s) {
            Rectangle()
                .fill(Color.accentWarm)
                .frame(width: 3)
            Text("\u{201C}\(prompt)\u{201D}")
                .font(.promptQuoteCompact)
                .foregroundStyle(Color.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(Spacing.m)
        .background(
            RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous)
                .fill(Color.accentTint)
        )
        .padding(.horizontal, Spacing.m)
        .padding(.bottom, Spacing.s)
        .accessibilityLabel("Prompt: \(prompt)")
    }

    private func noticeBanner(_ notice: String) -> some View {
        HStack(spacing: Spacing.s) {
            Image(systemName: "info.circle")
                .foregroundStyle(Color.accentWarm)
            Text(notice)
                .font(.captionText)
                .foregroundStyle(Color.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                viewModel.attachmentNotice = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.textSecondary)
            }
            .argoPlainButton()
            .accessibilityLabel("Dismiss notice")
        }
        .padding(.horizontal, Spacing.m)
        .padding(.vertical, Spacing.s)
        .background(Color.secondaryBackground)
    }

    // MARK: - Editor

    private var editor: some View {
        ZStack(alignment: .topLeading) {
            if viewModel.text.isEmpty {
                Text("Write what's on your mind…")
                    .font(.journalBody)
                    .foregroundStyle(Color.textSecondary.opacity(0.8))
                    .padding(.horizontal, Spacing.m + 5)
                    .padding(.top, Spacing.s + 8)
                    .allowsHitTesting(false)
            }
            TextEditor(text: $viewModel.text)
                .font(.journalBody)
                .foregroundStyle(Color.textPrimary)
                .scrollContentBackground(.hidden)
                .focused($editorFocused)
                .padding(.horizontal, Spacing.m)
                .accessibilityLabel("Journal text")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Bottom bar (attachments + media row)

    private var bottomBar: some View {
        VStack(spacing: 0) {
            if viewModel.hasVisibleAttachments {
                AttachmentStrip(
                    attachments: viewModel.attachments,
                    pendingAudioDuration: viewModel.pendingRecordingDuration,
                    loadingPhotoIDs: viewModel.loadingPhotoIDs,
                    isLoadingVideo: viewModel.isLoadingVideo,
                    isDisabled: false,
                    onRemoveDocument: { viewModel.removeDocument(id: $0) },
                    onRemovePhoto: { viewModel.removePhoto(id: $0) },
                    onRemoveVideo: { pendingDeletion = .video },
                    onRemoveAudio: { pendingDeletion = .audio(id: $0) }
                )
                .padding(.bottom, Spacing.s)
            }

            MediaRow(
                isRecording: recorder.isRecording,
                recordingLabel: recorder.elapsedLabel,
                isDisabled: importing,
                dictationState: viewModel.dictationState,
                onMic: handleMicTap,
                onHand: {
                    if allowVisualMedia() {
                        viewModel.attachments.handwritten = true
                        viewModel.persistDraftNow()
                        showPhotoSourceDialog = true
                    }
                },
                onPhoto: {
                    if allowVisualMedia() {
                        viewModel.attachments.handwritten = false
                        viewModel.persistDraftNow()
                        showPhotoSourceDialog = true
                    }
                },
                onVideo: { if allowVisualMedia() { showVideoSourceDialog = true } },
                onDictate: { Task { await viewModel.toggleDictation() } },
                onUpload: { showUploadPicker = true }
            )
        }
        .background(Color.appBackground.opacity(0.001)) // keep hit-testing sane
    }

    // MARK: - Capture handlers

    /// Runs the actual removal once the user confirms. The audio branch keeps
    /// the pre-existing rule that removing the chip while its background merge
    /// is still running must cancel that merge, or the clip would re-attach
    /// itself the moment the merge lands.
    private func performPendingDeletion(_ prompt: RecordingDeletionPrompt) {
        switch prompt {
        case .video:
            viewModel.removeVideo()
        case .audio(let id?):
            viewModel.removeAudio(id: id)
        case .audio(nil):
            recorder.cancel()
            viewModel.clearPendingRecording()
        case .discardDraft:
            discardAndDismiss()
        }
        pendingDeletion = nil
    }

    private func discardAndDismiss() {
        isDiscarding = true
        viewModel.discardDraft()
        dismiss()
    }

    private func allowVisualMedia() -> Bool {
        guard viewModel.canAttachVisualMedia(recorderActive: recorder.isActive) else {
            viewModel.attachmentNotice = AttachmentSet.visualMediaBlockedNotice
            return false
        }
        return true
    }

    private func handleMicTap() {
        if recorder.isActive {
            stopAndAttach()
            return
        }
        // A new recording is added next to any existing ones, never replacing them.
        viewModel.stopDictation()
        startRecording()
    }

    /// Starts the recorder and surfaces a non-permission start failure via
    /// the inline notice (permission denials show the Settings alert).
    private func startRecording() {
        guard !startingRecording else { return }
        startingRecording = true
        editorFocused = false
        Task {
            defer { startingRecording = false }
            // A just-stopped recording may still be merging. Its segment files and
            // draft manifest are reused by the next recording, so the merge must
            // land (and attach) before a new one starts, or the earlier recording
            // would be overwritten.
            guard await attachPendingRecording(recorder: recorder, viewModel: viewModel) else { return }
            let started = await recorder.start()
            if started {
                viewModel.attachmentNotice = nil
                isRecorderPresented = true
            } else if !recorder.permissionDenied {
                viewModel.attachmentNotice = "Recording couldn't start. Please try again."
            }
        }
    }

    private func stopAndAttach() {
        guard isRecorderPresented else { return }
        let interrupted = recorder.state == .paused(.interruption)
        // Capture the duration BEFORE the merge starts so the chip can show the
        // recorded time instantly, without waiting on the export.
        let pendingDuration = recorder.cumulativeElapsed
        recorder.finishAndBeginMerge()
        isRecorderPresented = false
        if pendingDuration > 0 {
            viewModel.beginPendingRecording(durationSec: pendingDuration)
        }
        let notice = recorder.captureNotice ?? (interrupted ? "Recording was interrupted." : nil)
        recordingAttachment = Task { [recorder, viewModel] in
            let attached = await attachPendingRecording(recorder: recorder, viewModel: viewModel)
            if attached, let notice { viewModel.attachmentNotice = notice }
            return attached
        }
    }

    /// Awaits any background merge and attaches the resulting clip. If the merge
    /// failed the recorder returns to `.paused`, so we re-present the panel with a
    /// notice rather than silently dropping the audio. Idempotent: safe to call
    /// from both Stop and a later recording start.
    /// Returns true when there is nothing left to finalize (ready to save).
    @discardableResult
    private func attachPendingRecording(recorder: RecordingSession, viewModel: CreateEntryViewModel) async -> Bool {
        if let audio = await recorder.awaitPendingMerge() {
            viewModel.attachAudio(audio)   // swaps the instant chip for the real clip
        }
        if recorder.isActive {
            // Merge failed → recorder is `.paused` again; bring the panel back and
            // drop the instant chip (there's no clip to keep).
            viewModel.clearPendingRecording()
            isRecorderPresented = true
            viewModel.attachmentNotice = "Couldn't finish the recording, tap Stop to try again."
            return false
        }
        // No clip attached (e.g. empty recording): make sure the instant chip
        // doesn't linger. (On success `attachAudio` already cleared it.)
        viewModel.clearPendingRecording()
        return true
    }

    /// Stages a spinner per item, then decodes each and resolves it in place.
    private func addPickedPhotos(_ dataItems: [Data]) {
        let ids = viewModel.beginLoadingPhotos(count: dataItems.count)
        guard !ids.isEmpty else { return }
        Task {
            for (index, data) in dataItems.enumerated() {
                let photo = await PhotoAttachment.make(from: data)
                viewModel.resolveLoadingPhoto(id: ids[index], photo: photo)
            }
        }
    }

    private func loadLibraryPhotos(_ items: [PhotosPickerItem]) async {
        let ids = viewModel.beginLoadingPhotos(count: items.count)
        guard !ids.isEmpty else { return }
        var failureCount = 0
        for (index, item) in items.enumerated() {
            if let data = try? await item.loadTransferable(type: Data.self) {
                let photo = await PhotoAttachment.make(from: data)
                viewModel.resolveLoadingPhoto(id: ids[index], photo: photo)
            } else {
                viewModel.dropLoadingPhoto(id: ids[index])
                failureCount += 1
            }
        }
        if failureCount > 0 {
            viewModel.attachmentNotice = failureCount == 1
                ? "1 photo couldn't be added."
                : "\(failureCount) photos couldn't be added."
        }
    }

    private func loadLibraryVideo(_ item: PhotosPickerItem) async {
        viewModel.beginLoadingVideo()
        guard let picked = try? await item.loadTransferable(type: PickedVideo.self) else {
            viewModel.endLoadingVideo()
            viewModel.attachmentNotice = "That video couldn't be loaded."
            return
        }
        handlePickedVideo(url: picked.url)
    }

    private func handlePickedVideo(url: URL) {
        viewModel.beginLoadingVideo()
        Task {
            let video = await VideoAttachment.make(from: url)
            viewModel.endLoadingVideo()
            if viewModel.attachments.videoNeedsReplacementConfirm {
                pendingVideo = video
            } else {
                viewModel.attachVideo(video)
            }
        }
    }

    private func handlePickedFile(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result else {
            if case .failure(let error) = result, (error as NSError).code != NSUserCancelledError {
                viewModel.attachmentNotice = "Couldn't open the selection."
            }
            return
        }
        guard allowVisualMedia(), !importing else { return }
        importing = true
        viewModel.attachmentNotice = nil
        Task {
            defer { importing = false }
            var failures: [String] = []
            for source in urls {
                do {
                    let (kind, url) = try await Task.detached { try UploadFileKind.stage(source) }.value
                    var keep = false
                    defer { if !keep { try? FileManager.default.removeItem(at: url) } }
                    guard !isDiscarding, !viewModel.didSave else { return }
                    switch kind {
                    case .document:
                        viewModel.attachDocument(DocumentAttachment(url: url, name: source.lastPathComponent))
                        keep = true
                    case .image:
                        guard viewModel.attachments.photos.count < AttachmentSet.maxPhotos else {
                            failures.append("Photo limit reached (20).")
                            continue
                        }
                        let data = try await Task.detached { try Data(contentsOf: url) }.value
                        guard UIImage(data: data) != nil else { throw MediaCacheError.invalidMedia }
                        let photo = await PhotoAttachment.make(from: data)
                        viewModel.addPhotos([photo])
                    case .audio:
                        let clip = try await UploadFileKind.voiceClip(url, displayName: source.lastPathComponent)
                        keep = clip.url == url
                        viewModel.attachAudio(clip)
                    case .video:
                        let asset = AVURLAsset(url: url)
                        if try await asset.loadTracks(withMediaType: .video).isEmpty {
                            let clip = try await UploadFileKind.voiceClip(url, displayName: source.lastPathComponent)
                            keep = clip.url == url
                            viewModel.attachAudio(clip)
                        } else if viewModel.attachments.video != nil && urls.count > 1 {
                            failures.append("Only one video can be attached.")
                        } else {
                            guard try await asset.load(.isPlayable) else { throw MediaCacheError.invalidMedia }
                            let video = await VideoAttachment.make(from: url)
                            if viewModel.attachments.videoNeedsReplacementConfirm { pendingVideo = video }
                            else { viewModel.attachVideo(video) }
                            keep = true
                        }
                    case .unsupported: throw MediaCacheError.invalidMedia
                    }
                } catch {
                    failures.append("Couldn't read \(source.lastPathComponent). Check the file format and access.")
                }
            }
            if let first = failures.first {
                viewModel.attachmentNotice = failures.count == 1 ? first : "\(failures.count) files skipped. \(first)"
            }
        }
    }

    // MARK: - Alert bindings & helpers

    private var replaceVideoAlertBinding: Binding<Bool> {
        Binding(
            get: { pendingVideo != nil },
            set: { if !$0 { pendingVideo = nil } }
        )
    }

    private var dictationDeniedBinding: Binding<Bool> {
        Binding(
            get: { viewModel.showDictationDeniedAlert },
            set: { viewModel.showDictationDeniedAlert = $0 }
        )
    }

    private func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}

// MARK: - Picker presentation

/// Groups the four picker presentations so the main body stays readable.
private struct CreateEntryPickersModifier: ViewModifier {

    @Binding var showPhotoCamera: Bool
    @Binding var showVideoCamera: Bool
    @Binding var showPhotoLibrary: Bool
    @Binding var showVideoLibrary: Bool
    @Binding var photoPickerItems: [PhotosPickerItem]
    @Binding var videoPickerItem: PhotosPickerItem?
    let remainingPhotoSlots: Int
    let onPhotosData: ([Data]) -> Void
    let onVideoURL: (URL) -> Void
    @Binding var showUploadPicker: Bool
    let onPickedFile: (Result<[URL], Error>) -> Void

    func body(content: Content) -> some View {
        content
            #if !os(visionOS)
            .fullScreenCover(isPresented: $showPhotoCamera) {
                MultiPhotoCameraView(
                    remainingSlots: remainingPhotoSlots,
                    onComplete: { datas in
                        showPhotoCamera = false
                        onPhotosData(datas)
                    }
                )
                .ignoresSafeArea()
            }
            .fullScreenCover(isPresented: $showVideoCamera) {
                CameraPicker(mode: .video, onVideo: onVideoURL)
                    .ignoresSafeArea()
            }
            #endif
            .photosPicker(
                isPresented: $showPhotoLibrary,
                selection: $photoPickerItems,
                maxSelectionCount: AttachmentSet.maxPhotos,
                matching: .images
            )
            .photosPicker(
                isPresented: $showVideoLibrary,
                selection: $videoPickerItem,
                matching: .videos
            )
            .fileImporter(
                isPresented: $showUploadPicker,
                allowedContentTypes: UploadFileKind.allowedContentTypes,
                allowsMultipleSelection: true,
                onCompletion: onPickedFile
            )
    }
}

// MARK: - Previews

#Preview("Empty") {
    CreateEntryView(
        request: CreateEntryRequest(),
        services: AppServices.mocks()
    )
}

#Preview("Prompt banner") {
    CreateEntryView(
        request: CreateEntryRequest(promptText: MockData.cannedDailyPrompt),
        services: AppServices.mocks()
    )
}

#Preview("With attachments") {
    CreateEntryView(viewModel: .previewSeeded { viewModel in
        viewModel.text = "A golden-hour walk through the old orchard."
        viewModel.attachments.addPhotos([
            .init(imageData: Data(), thumbnail: .previewSwatch(.systemOrange)),
            .init(imageData: Data(), thumbnail: .previewSwatch(.systemTeal)),
        ])
    })
}

#Preview("Dark, prompt") {
    CreateEntryView(
        request: CreateEntryRequest(promptText: MockData.cannedDailyPrompt),
        services: AppServices.mocks()
    )
    .preferredColorScheme(.dark)
}

// MARK: Preview helpers

extension CreateEntryViewModel {
    /// Builds a mock-backed view model and lets the preview seed state.
    @MainActor
    static func previewSeeded(
        _ seed: (CreateEntryViewModel) -> Void
    ) -> CreateEntryViewModel {
        let viewModel = CreateEntryViewModel(
            request: CreateEntryRequest(),
            dependencies: CreateEntryDependencies(services: AppServices.mocks())
        )
        seed(viewModel)
        return viewModel
    }
}

private extension UIImage {
    /// Solid-color swatch used as a stand-in photo thumbnail in previews.
    static func previewSwatch(_ color: UIColor) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).image { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
    }
}
