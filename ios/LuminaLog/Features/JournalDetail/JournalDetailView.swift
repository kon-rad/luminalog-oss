import SwiftUI
import QuickLook

/// Navigation route to a journal entry's detail screen.
/// Home and the Journal list push this value onto their NavigationStacks.
struct JournalDetailRoute: Hashable {
    let entryId: String
}

/// Journal Detail screen (design §4): entry title + date, Main / Insights /
/// Prompts tabs, and the four per-type Main content variants.
struct JournalDetailView: View {

    @StateObject private var viewModel: JournalDetailViewModel
    @ObservedObject private var processingProgress = EntryProcessingProgress.shared
    @ObservedObject private var connectivity = ConnectivityMonitor.shared

    // Keep the local snapshot across draft cleanup until the live entry arrives.
    @State private var pendingDraft: DraftEntry?
    private let draftStore: DraftStore?
    private let journals: JournalRepository
    private let profiles: ProfileRepository
    private let ai: AIService
    private let media: MediaUploader
    /// Opens the Create flow seeded with a generated prompt (design §4 Tab 3).
    private let onPrompt: (CreateEntryRequest) -> Void
    /// Retries a background upload/save that failed after dismissal. Nil in
    /// previews (the retry affordance is then hidden).
    private let onRetryProcessing: ((String) -> Void)?

    @State private var selectedTab: JournalDetailTab
    /// Page the handwriting gallery is open on; nil while closed.
    @State private var galleryStart: JournalImageGalleryStart?
    @State private var isEditingTranscript = false
    @State private var isShowingOptions = false
    @State private var isEditingEntry = false

    @Environment(\.dismiss) private var dismiss

    init(
        entryId: String,
        pendingDraft: DraftEntry? = nil,
        draftStore: DraftStore? = nil,
        journals: JournalRepository,
        profiles: ProfileRepository,
        ai: AIService,
        media: MediaUploader,
        onPrompt: @escaping (CreateEntryRequest) -> Void,
        onRetryProcessing: ((String) -> Void)? = nil,
        initialTab: JournalDetailTab = .main
    ) {
        _pendingDraft = State(initialValue: pendingDraft)
        self.draftStore = draftStore
        _viewModel = StateObject(
            wrappedValue: JournalDetailViewModel(
                entryId: entryId,
                journals: journals,
                ai: ai,
                media: media,
                profiles: profiles,
                backgroundActivity: UIKitBackgroundActivity()
            )
        )
        self.journals = journals
        self.profiles = profiles
        self.ai = ai
        self.media = media
        self.onPrompt = onPrompt
        self.onRetryProcessing = onRetryProcessing
        _selectedTab = State(initialValue: initialTab)
    }

    private var displayedEntry: JournalEntry? {
        viewModel.entry ?? pendingDraft?.savedEntry
    }

    private var awaitingSave: Bool {
        guard let entry = viewModel.entry else { return pendingDraft != nil }
        switch entry.processingStatus {
        case .processing, .uploading, .saving: return true
        default: return false
        }
    }

    var body: some View {
        ZStack {
            Color.appBackground
                .ignoresSafeArea()

            if let entry = displayedEntry {
                loadedBody(entry)
            } else if viewModel.hasLoaded {
                EmptyStateView(
                    systemImage: "book.closed",
                    title: "Entry not found",
                    message: "This journal entry is no longer available."
                )
            } else {
                ProgressView()
                    .tint(Color.accentWarm)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if let entry = displayedEntry {
                    TypePill(type: entry.type, iconOnly: true)
                }
            }
            .hidesToolbarGlassBackground()
            ToolbarItem(placement: .topBarTrailing) {
                if viewModel.entry != nil && !awaitingSave {
                    Button {
                        isShowingOptions = true
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Entry options")
                }
            }
        }
        .onChange(of: viewModel.entry?.id) { _, id in
            if id != nil { pendingDraft = nil }
        }
        .task {
            await viewModel.start()
        }
    }

    // MARK: - Layout

    private func loadedBody(_ entry: JournalEntry) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            titleHeader(entry)
                .padding(.horizontal, Spacing.screenMargin)
                .padding(.bottom, Spacing.m)

            processingBanner(entry)

            DetailTabBar(selection: $selectedTab)
                .disabled(awaitingSave)

            if awaitingSave {
                pendingContent(entry)
            } else if selectedTab == .map {
                // The map lives OUTSIDE the ScrollView: it needs the full remaining
                // height, and it owns its own pan/zoom gestures, which would fight a
                // parent scroll view.
                CognitiveMapView(entry: entry) {
                    await viewModel.generateCognitiveMap()
                }
                .padding(.bottom, AppTabBar.scrollBottomPadding)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        Group {
                            switch selectedTab {
                            case .main:
                                mainTab(entry)
                            case .insights:
                                insightsTab(entry)
                            case .prompts:
                                promptsTab(entry)
                            case .related:
                                RelatedTabView(entryId: entry.id, ai: ai)
                            case .more:
                                EntryMoreTabView(entry: entry, onPrompt: onPrompt)
                            case .map:
                                // Handled above, outside the ScrollView.
                                EmptyView()
                            }
                        }
                        .padding(Spacing.screenMargin)

                        // Colophon endpiece: a quiet decorative mark that greets the
                        // reader at the bottom of every tab once they scroll to the end.
                        ColophonEndpiece()
                            .padding(.top, Spacing.l)
                            .padding(.bottom, Spacing.m)
                    }
                    .frame(maxWidth: 640)
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, AppTabBar.scrollBottomPadding)
                }
            }
        }
        .sheet(isPresented: $isEditingTranscript) {
            if let entry = viewModel.entry {
                TranscriptEditorView(
                    entryId: entry.id,
                    entryCreatedAt: entry.createdAt,
                    initialText: entry.content,
                    journals: journals,
                    profiles: profiles,
                    ai: ai,
                    media: media
                )
            }
        }
        .sheet(isPresented: $isShowingOptions) {
            if let entry = viewModel.entry {
                EntryOptionsView(
                    entry: entry,
                    onEdit: { isEditingEntry = true },
                    onDelete: {
                        isShowingOptions = false
                        Task { await viewModel.delete() }
                    }
                )
            }
        }
        .sheet(isPresented: $isEditingEntry) {
            if let entry = viewModel.entry {
                EntryEditView(entry: entry, journals: journals, profiles: profiles, ai: ai)
            }
        }
        .onChange(of: viewModel.didDelete) { _, didDelete in
            if didDelete { dismiss() }
        }
        .alert("Couldn't delete entry", isPresented: $viewModel.deleteFailed) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("Your entry and its retry draft were kept. Check your connection and try again.")
        }
    }

    private func pendingContent(_ entry: JournalEntry) -> some View {
        let stage = processingProgress.labels[entry.id] ?? entry.statusBadgeText
        return ScrollView {
            VStack(alignment: .leading, spacing: Spacing.m) {
                Text(entry.createdAt.formatted(date: .long, time: .shortened))
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)
                if !entry.content.isEmpty && entry.content != entry.displayTitle {
                    Text(entry.content).font(.uiBody).foregroundStyle(Color.textPrimary)
                }
                VStack(spacing: Spacing.s) {
                    if connectivity.isOnline, let stage {
                        ProgressView()
                            .tint(Color.accentWarm)
                        Text(stage)
                    } else {
                        Image(systemName: connectivity.isOnline ? "icloud.and.arrow.up" : "icloud.slash")
                            .foregroundStyle(Color.accentWarm)
                        Text(connectivity.isOnline
                             ? "Saved on this device. Waiting to sync."
                             : "Saved on this device. Sync resumes when you’re back online.")
                    }
                }
                .font(.captionText)
                .foregroundStyle(Color.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, Spacing.l)
                .accessibilityElement(children: .combine)

                if let pendingDraft, let draftStore {
                    PendingEntryMedia(draft: pendingDraft, store: draftStore)
                }
            }
            .padding(Spacing.screenMargin)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
            .padding(.bottom, AppTabBar.scrollBottomPadding)
        }
    }

    @ViewBuilder
    private func processingBanner(_ entry: JournalEntry) -> some View {
        if entry.processingStatus == .failed {
            HStack(spacing: Spacing.s) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.danger)
                Text(entry.processingError ?? "Processing didn't finish. Please retry.")
                    .fixedSize(horizontal: false, vertical: true)
                    .font(.captionText)
                    .foregroundStyle(Color.danger)
                Spacer()
                if let onRetryProcessing {
                    Button {
                        onRetryProcessing(entry.id)
                    } label: {
                        Text("Retry")
                            .font(.captionText.weight(.semibold))
                            .foregroundStyle(Color.accentWarm)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .argoPlainButton()
                    .accessibilityLabel("Retry upload")
                }
            }
            .padding(.horizontal, Spacing.screenMargin)
            .padding(.bottom, Spacing.s)
        }
    }

    private func titleHeader(_ entry: JournalEntry) -> some View {
        Text(entry.displayTitle)
            .font(.journalDetailTitle)
            .foregroundStyle(Color.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Main tab

    private func mainTab(_ entry: JournalEntry) -> some View {
        VStack(alignment: .leading, spacing: Spacing.l) {
            if entry.type == .hand {
                handImageGrid(entry)
            }
            summarySection(entry)
            #if os(visionOS)
            PhotoWorlds(entry: entry, journals: journals, media: media).id(entry.id)
            #endif

            VStack(alignment: .leading, spacing: Spacing.s) {
                if !entry.content.isEmpty {
                    HStack {
                        Spacer()
                        CopyButton(text: entry.content, accessibilityText: "Copy entry")
                    }
                }

                ForEach(Array(entry.media.filter { $0.kind == .document }.enumerated()), id: \.element.s3Key) { index, item in
                    EntryDocumentView(media: media, key: item.s3Key, number: index + 1)
                }
                if entry.type == .voice || entry.type == .video {
                    ForEach(entry.media.filter { $0.kind == .image }, id: \.s3Key) { item in
                        EntryImageView(item: item, media: media)
                    }
                }
                if entry.type == .voice, let video = entry.media.first(where: { $0.kind == .video }) {
                    VideoPlayerCard(item: video, media: media)
                }
                switch entry.type {
                case .text:
                    textContent(entry)
                case .image:
                    imageContent(entry)
                case .hand:
                    handContent(entry)
                case .voice:
                    voiceContent(entry)
                case .video:
                    videoContent(entry)
                }
            }

            excludeFromShareToggle(entry)
        }
    }

    private func excludeFromShareToggle(_ entry: JournalEntry) -> some View {
        Toggle(
            "Exclude from shareable insights",
            isOn: Binding(
                get: { viewModel.entry?.excludeFromShare ?? false },
                set: { viewModel.setExcludeFromShare($0) }
            )
        )
        .font(.captionText)
        .foregroundStyle(Color.textSecondary)
        .tint(Color.accentWarm)
        .padding(.top, Spacing.s)
    }

    @ViewBuilder
    private func summarySection(_ entry: JournalEntry) -> some View {
        if let summary = entry.summary {
            SummaryCard(
                text: summary.text,
                showsRegenerate: viewModel.isSummaryStale,
                isRegenerating: viewModel.summaryState == .loading,
                onRegenerate: { Task { await viewModel.generateSummary() } }
            )
        } else if !entry.content.isEmpty {
            // Only show generation states when content exists to summarize.
            switch viewModel.summaryState {
            case .loading:
                SummaryPendingCard()
            case .failed:
                SummaryRetryRow {
                    Task { await viewModel.generateSummary() }
                }
            case .idle:
                EmptyView()
            }
        }
    }

    // MARK: Main content variants

    private func textContent(_ entry: JournalEntry) -> some View {
        Text(entry.content)
            .font(.journalBody)
            .foregroundStyle(Color.textPrimary)
            .lineSpacing(6)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Spacing.cardPaddingH)
            .padding(.vertical, Spacing.cardPaddingV)
            .background(
                RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous)
                    .fill(Color.cardBackground)
                    .overlay(
                        RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous)
                            .strokeBorder(Color.line, lineWidth: 1)
                    )
            )
    }

    private func imageContent(_ entry: JournalEntry) -> some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            ForEach(entry.media.filter { $0.kind == .image }, id: \.s3Key) { item in
                EntryImageView(item: item, media: media)
            }

            // One player per recorded voice memo.
            ForEach(entry.media.filter { $0.kind == .audio }, id: \.s3Key) { item in
                AudioPlayerCard(item: item, media: media)
            }

            // Always editable for image entries, even when there's no text yet.
            TranscriptBlock(
                label: "Transcribed text",
                text: entry.content.isEmpty
                    ? "No transcript yet. Tap Edit to add one."
                    : entry.content,
                onEdit: { isEditingTranscript = true },
                copyText: entry.content
            )
        }
    }

    @ViewBuilder
    private func handImageGrid(_ entry: JournalEntry) -> some View {
        let images = entry.media.filter { $0.kind == .image }
        if !images.isEmpty {
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 6),
                alignment: .leading,
                spacing: 4
            ) {
                ForEach(images.indices, id: \.self) { index in
                    HandImageThumbnail(item: images[index], media: media, pageNumber: index + 1) {
                        galleryStart = JournalImageGalleryStart(index: index)
                    }
                }
            }
            .fullScreenCover(item: $galleryStart) { start in
                JournalImageGallery(items: images, media: media, startIndex: start.index)
            }
        }
    }

    private func handContent(_ entry: JournalEntry) -> some View {
        TranscriptBlock(
            label: "Transcribed text",
            text: entry.content.isEmpty
                ? "No transcript yet. Tap Edit to add one."
                : entry.content,
            onEdit: { isEditingTranscript = true },
            copyText: entry.content,
            rendersMarkdown: true
        )
    }

    private func voiceContent(_ entry: JournalEntry) -> some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            ForEach(entry.media.filter { $0.kind == .audio }, id: \.s3Key) { item in
                AudioPlayerCard(item: item, media: media)
            }

            transcriptSection(entry, label: "Transcript")
        }
    }

    private func videoContent(_ entry: JournalEntry) -> some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            if let item = entry.media.first(where: { $0.kind == .video }) {
                VideoPlayerCard(item: item, media: media)
            }

            transcriptSection(entry, label: "Transcript")
        }
    }

    @ViewBuilder
    private func transcriptSection(_ entry: JournalEntry, label: String) -> some View {
        switch entry.transcriptStatus {
        case .processing:
            transcribingHint
        case .failed, .unsupported:
            // `.unsupported` is terminal for the auto-backfill but still shows the
            // failed row so the user can force a manual retry.
            transcriptFailedRow
        case .ready, nil:
            if !entry.content.isEmpty {
                TranscriptBlock(label: label, text: entry.content)
            }
        }
    }

    private var transcribingHint: some View {
        HStack(spacing: Spacing.s) {
            ProgressView()
                .controlSize(.small)
                .tint(Color.accentWarm)
            Text(viewModel.transcriptRetryState == .loading ? "Retrying…" : "Transcribing…")
                .font(.captionText)
                .foregroundStyle(Color.textSecondary)
            Spacer()
            if viewModel.transcriptRetryState != .loading {
                Button {
                    Task { await viewModel.retryTranscription() }
                } label: {
                    Text("Retry")
                        .font(.captionText.weight(.semibold))
                        .foregroundStyle(Color.accentWarm)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .argoPlainButton()
                .accessibilityLabel("Retry transcription")
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .padding(.horizontal, Spacing.screenMargin)
        .background(
            RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous)
                .fill(Color.secondaryBackground)
        )
        .accessibilityLabel(viewModel.transcriptRetryState == .loading ? "Retrying" : "Transcribing")
    }

    private var transcriptFailedRow: some View {
        HStack(spacing: Spacing.s) {
            Text(viewModel.transcriptRetryState == .failed
                ? "Retry failed."
                : "Transcription failed.")
                .font(.captionText)
                .foregroundStyle(viewModel.transcriptRetryState == .failed
                    ? Color.danger
                    : Color.textSecondary)

            if viewModel.transcriptRetryState == .loading {
                HStack(spacing: Spacing.xs) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(Color.accentWarm)
                    Text("Retrying…")
                        .font(.captionText.weight(.semibold))
                        .foregroundStyle(Color.textSecondary)
                }
                .frame(minHeight: 44)
                .accessibilityLabel("Retrying transcription")
            } else {
                Button {
                    Task { await viewModel.retryTranscription() }
                } label: {
                    HStack(spacing: Spacing.xs) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .semibold))
                        Text(viewModel.transcriptRetryState == .failed ? "Try Again" : "Retry")
                    }
                    .font(.captionText.weight(.semibold))
                    .foregroundStyle(Color.accentWarm)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .argoPlainButton()
                .accessibilityLabel("Retry transcription")
            }

            Spacer()
        }
        .padding(.horizontal, Spacing.screenMargin)
        .background(
            RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous)
                .fill(Color.secondaryBackground)
        )
    }

    // MARK: - Insights tab

    /// True while the entry's AI fields (summary + insights + prompts) are still
    /// being generated — the Insights/Prompts tabs show a quiet "analyzing" state
    /// until then, and once generation settles an absent field means "none".
    ///
    /// The in-flight signal differs by path. On the zero-knowledge path the client
    /// generates + persists the AI itself and NEVER advances `vector.status`, so
    /// keying off `.pending` there leaves the spinner up forever (ADR-0081); the
    /// real signal is the view model's generation state. On the legacy path the
    /// server produces the AI at index time, so `vector.status == .pending` is the
    /// signal and a terminal status (`.indexed`/`.failed`) means "none".
    private func aiIsPending(_ entry: JournalEntry) -> Bool {
        guard !entry.content.isEmpty else { return false }
        if DevFlags.aiModel1 {
            return viewModel.summaryState == .loading
        }
        return entry.vector.status == .pending
    }

    /// Read-only Insights tab: displays the server-generated insights stored on
    /// the entry (produced with the summary + prompts in one call at index time).
    /// No generate/regenerate affordance.
    @ViewBuilder
    private func insightsTab(_ entry: JournalEntry) -> some View {
        if let insights = entry.insights, !insights.text.isEmpty {
            VStack(alignment: .leading, spacing: Spacing.m) {
                HStack {
                    Spacer()
                    CopyButton(text: insights.text, accessibilityText: "Copy insights")
                }

                MarkdownText(insights.text, style: .insights)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if aiIsPending(entry) {
            aiPendingRow("Analyzing your entry…")
        } else {
            EmptyStateView(
                systemImage: "sparkles",
                title: "No insights yet",
                message: "You can request a fresh summary, insights and prompts together."
            )
            if !entry.content.isEmpty && !EntryAIGenerator.awaitingTranscript(entry) {
                Button("Regenerate summary and details") {
                    Task { await viewModel.generateSummary() }
                }
            }
        }
    }

    /// Quiet in-flight row shown on the Insights/Prompts tabs while the entry's
    /// AI fields are still being generated server-side.
    private func aiPendingRow(_ label: String) -> some View {
        HStack(spacing: Spacing.s) {
            ProgressView()
                .controlSize(.small)
                .tint(Color.accentWarm)
            Text(label)
                .font(.captionText)
                .foregroundStyle(Color.textSecondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .padding(.horizontal, Spacing.screenMargin)
        .background(
            RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous)
                .fill(Color.secondaryBackground)
        )
        .accessibilityLabel(label)
    }

    // MARK: - Prompts tab

    /// Read-only Prompts tab: displays the five server-generated follow-up
    /// prompts stored on the entry. Tapping one still seeds a new entry; there is
    /// no generate/regenerate affordance.
    @ViewBuilder
    private func promptsTab(_ entry: JournalEntry) -> some View {
        if let prompts = entry.prompts, !prompts.items.isEmpty {
            VStack(alignment: .leading, spacing: Spacing.s) {
                ForEach(Array(prompts.items.enumerated()), id: \.offset) { _, prompt in
                    PromptCard.listItem(question: prompt) {
                        onPrompt(CreateEntryRequest(promptText: prompt))
                    }
                }
            }
        } else if aiIsPending(entry) {
            aiPendingRow("Writing prompts…")
        } else {
            EmptyStateView(
                systemImage: "lightbulb",
                title: "No prompts yet",
                message: "You can request a fresh summary, insights and prompts together."
            )
            if !entry.content.isEmpty && !EntryAIGenerator.awaitingTranscript(entry) {
                Button("Regenerate summary and details") {
                    Task { await viewModel.generateSummary() }
                }
            }
        }
    }
}

// MARK: - Previews

#Preview("Text") {
    JournalDetailPreview(entryId: "demo-entry-01")
}

#Preview("Voice") {
    JournalDetailPreview(entryId: "demo-entry-02")
}

#Preview("Image") {
    JournalDetailPreview(entryId: "demo-entry-04")
}

#Preview("Video") {
    JournalDetailPreview(entryId: "demo-entry-06")
}

#Preview("Insights, saved") {
    JournalDetailPreview(entryId: "demo-entry-02", tab: .insights)
}

#Preview("Insights, empty") {
    JournalDetailPreview(entryId: "demo-entry-01", tab: .insights)
}

#Preview("Prompts, saved") {
    JournalDetailPreview(entryId: "demo-entry-01", tab: .prompts)
}

#Preview("Prompts, empty") {
    JournalDetailPreview(entryId: "demo-entry-04", tab: .prompts)
}

#Preview("Dark, Voice") {
    JournalDetailPreview(entryId: "demo-entry-02")
        .preferredColorScheme(.dark)
}

private struct JournalDetailPreview: View {
    let entryId: String
    var tab: JournalDetailTab = .main

    var body: some View {
        NavigationStack {
            JournalDetailView(
                entryId: entryId,
                journals: MockJournalRepository(),
                profiles: MockProfileRepository(),
                ai: MockAIService(),
                media: MockMediaUploader(),
                onPrompt: { _ in },
                initialTab: tab
            )
        }
    }
}

private extension ToolbarContent {
    /// Drops the system Liquid Glass capsule that iOS 26 wraps around toolbar
    /// items, so the type pill reads as a single solid-colored tag (no nested
    /// light envelope). No-op on earlier OS versions.
    @ToolbarContentBuilder
    func hidesToolbarGlassBackground() -> some ToolbarContent {
        #if os(visionOS)
        self
        #else
        if #available(iOS 26, *) {
            self.sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
        #endif
    }
}

private struct EntryDocumentView: View {
    let media: MediaUploader
    let key: String
    let number: Int
    @State private var file: URL?
    @State private var preview: URL?
    @State private var loading = false
    @State private var failed = false

    var body: some View {
        HStack {
            Button {
                if let file { preview = file; return }
                loading = true
                Task {
                    defer { loading = false }
                    do {
                        let source = try await media.localFileURL(for: key)
                        let result = try await Task.detached { try DocumentFile.unpack(source) }.value
                        file = result
                        preview = result
                        failed = false
                    } catch { failed = true }
                }
            } label: {
                Label(file?.lastPathComponent ?? (failed ? "Retry document \(number)" : "Open document \(number)"),
                      systemImage: "doc").frame(minHeight: 44)
            }
            .disabled(loading)
            if loading { ProgressView() }
            if let file { ShareLink(item: file) }
        }
        .quickLookPreview($preview)
        .onDisappear {
            if let file { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
            file = nil
        }
    }
}
