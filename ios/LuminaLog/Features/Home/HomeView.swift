import SwiftUI

/// Home screen (design §2): wordmark + greeting, daily prompt hero,
/// word stat cards, and the latest 10 entries.
struct HomeView: View {
    @Environment(\.allowanceService) private var allowanceService
    @State private var showBalance = false
    @Environment(\.isActiveTab) private var isActiveTab

    @StateObject private var viewModel: HomeViewModel
    @StateObject private var soulViewModel: SoulViewModel
    private enum Visualization: String, CaseIterable { case map = "Map", constellation = "Constellation" }
    @State private var visualization = Visualization.map
    @Binding private var mapRequest: UUID?
    @StateObject private var mapModel = HomeMapModel()
    @State private var refreshID = 0
    @State private var lastRefresh = 0
    private let chats: ChatRepository?
    private let speech: SpeechTranscriber?
    private let vaultRouter: VaultBackendRouter?
    @State private var showSoulFullScreen = false
    /// True while a finger is on the galaxy panel — disables the outer ScrollView
    /// so dragging orbits the galaxy instead of scrolling the page.
    @GestureState private var galaxyTouched = false

    /// Opens the Create flow, optionally seeded with a prompt.
    let onStartJournaling: (String?) -> Void
    /// Switches the shell to the Journal tab ("Show more").
    let onShowMore: () -> Void
    /// Opens the Create flow from a detail-screen prompt card.
    let onPrompt: (CreateEntryRequest) -> Void

    // Retained for the Journal Detail navigation destination.
    private let journals: JournalRepository
    private let profiles: ProfileRepository
    private let ai: AIService
    private let soul: SoulService
    private let media: MediaUploader
    private let dailyReports: DailyReportRepository
    private let failedReports: FailedReportStore
    private let onRetryProcessing: ((String) -> Void)?
    private let onStartJournalChat: ((String, String, ChatKind) -> Void)?
    private let activity: AppActivityMonitor
    /// Used on launch to sweep up crash/dismiss-mid-recording drafts.
    private let drafts: DraftStore
    /// Reopens a draft in the Create flow.
    let onResumeDraft: (String) -> Void

    init(
        mapRequest: Binding<UUID?> = .constant(nil),
        vaultRouter: VaultBackendRouter? = nil,
        speech: SpeechTranscriber? = nil,
        journals: JournalRepository,
        profiles: ProfileRepository,
        ai: AIService,
        soul: SoulService,
        media: MediaUploader,
        dailyReports: DailyReportRepository,
        failedReports: FailedReportStore,
        activity: AppActivityMonitor,
        drafts: DraftStore,
        chats: ChatRepository? = nil,
        currentUserId: String? = nil,
        onStartJournaling: @escaping (String?) -> Void,
        onShowMore: @escaping () -> Void,
        onPrompt: @escaping (CreateEntryRequest) -> Void,
        onResumeDraft: @escaping (String) -> Void,
        onRetryProcessing: ((String) -> Void)? = nil,
        onStartJournalChat: ((String, String, ChatKind) -> Void)? = nil
    ) {
        _mapRequest = mapRequest
        self.vaultRouter = vaultRouter
        self.chats = chats
        self.speech = speech
        self.activity = activity
        _viewModel = StateObject(
            wrappedValue: HomeViewModel(journals: journals, profiles: profiles, ai: ai, dailyReports: dailyReports, activity: activity, drafts: drafts, chats: chats, currentUserId: currentUserId)
        )
        _soulViewModel = StateObject(wrappedValue: SoulViewModel(service: soul))
        self.journals = journals
        self.profiles = profiles
        self.ai = ai
        self.soul = soul
        self.media = media
        self.dailyReports = dailyReports
        self.failedReports = failedReports
        self.drafts = drafts
        self.onStartJournaling = onStartJournaling
        self.onShowMore = onShowMore
        self.onPrompt = onPrompt
        self.onResumeDraft = onResumeDraft
        self.onRetryProcessing = onRetryProcessing
        self.onStartJournalChat = onStartJournalChat
    }

    /// Changes when the user taps this tab's icon; the stack returns to its first page.
    @Environment(\.tabResetToken) private var tabResetToken
    @State private var path = NavigationPath()

    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var hasRoom = false

    private var expanded: Bool { hasRoom && !typeSize.isAccessibilitySize }

    private var columns: AnyLayout {
        expanded
            ? AnyLayout(HStackLayout(alignment: .top, spacing: Spacing.cardGap))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.cardGap))
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.cardGap) {
                    header
                    if let allowanceService {
                        AllowanceSettingsRow(service: allowanceService, showGuidance: true) {
                            showBalance = true
                        }
                    }
                    columns {
                        VStack(spacing: Spacing.cardGap) {
                            if !expanded { soulSection }
                            promptCard
                            statsRow
                            if expanded { soulSection }
                        }
                        .frame(maxWidth: .infinity)
                        VStack(alignment: .leading, spacing: Spacing.cardGap) {
                            reflectionsScroll
                                .fixedSize(horizontal: false, vertical: true)
                            recentSection
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                .padding(.horizontal, Spacing.screenMargin)
                .padding(.top, Spacing.screenMargin)
                .padding(.bottom, Spacing.m)
            }
            .onGeometryChange(for: Bool.self) { $0.size.width >= 640 } action: { hasRoom = $0 }
            .scrollDisabled(galaxyTouched)
            .background(Color.appBackground.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .sheet(isPresented: $viewModel.showMilestone, onDismiss: {
                if viewModel.pendingShowReport {
                    viewModel.pendingShowReport = false
                    viewModel.showReport = true
                }
            }) {
                MilestonePopupView(
                    target: viewModel.goalTarget,
                    earnedToday: viewModel.milestoneEarnedToday,
                    onGenerate: {
                        viewModel.pendingShowReport = true
                        viewModel.showMilestone = false
                    },
                    onDismiss: { viewModel.showMilestone = false }
                )
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .presentationBackground(Color.appBackground)
                .presentationCornerRadius(CornerRadius.xLarge)
            }
            .fullScreenCover(isPresented: $viewModel.showReport) {
                DailyInsightsReportView(ai: ai, reports: dailyReports, date: nil, failedReports: failedReports)
                    .tracksInterruptionSurface(activity)
            }
            .navigationDestination(for: ChatRoute.self) { route in
                if let chats, let speech {
                    if route.kind == .voice {
                        VoiceCallDetailView(chatId: route.chatId, repository: chats, media: media)
                    } else {
                        ChatView(chatId: route.chatId, kind: route.kind, title: route.title,
                                 journalTitle: route.journalTitle, isNew: false, chats: chats, ai: ai, speech: speech)
                    }
                }
            }
            .navigationDestination(for: JournalDetailRoute.self) { route in
                JournalDetailView(
                    entryId: route.entryId,
                    journals: journals,
                    profiles: profiles,
                    ai: ai,
                    media: media,
                    onPrompt: onPrompt,
                    onRetryProcessing: onRetryProcessing,
                    onStartJournalChat: onStartJournalChat
                )
                .tracksInterruptionSurface(activity)
            }
        }
        .onChange(of: mapRequest, initial: true) { _, request in
            guard request != nil else { return }
            path = NavigationPath()
            visualization = .map
            showSoulFullScreen = true
            mapRequest = nil
        }
        .sheet(isPresented: $showBalance) {
            if let allowanceService {
                NavigationStack {
                    AllowanceView(service: allowanceService)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { showBalance = false }
                            }
                        }
                }
            }
        }
        .onChange(of: tabResetToken) { _, _ in path = NavigationPath() }
        .task {
            await drafts.recoverDanglingRecordings(using: RecordingMerger())
        }
        .task(id: isActiveTab) {
            if isActiveTab { viewModel.start() } else { viewModel.stop() }
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text("Argo")
                .font(.captionText.weight(.semibold))
                .foregroundStyle(Color.accentWarm)
                .textCase(.uppercase)
                .kerning(1.2)

            Text(viewModel.greeting)
                .font(.journalTitle)
                .foregroundStyle(Color.textPrimary)
        }
        .padding(.top, Spacing.s)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Soul constellation (hero)

    private var soulSection: some View {
        VStack(spacing: Spacing.m) {
            Group {
                if visualization == .map {
                    mapPanel.frame(height: 340)
                } else {
                    SoulGalaxyPanel(viewModel: soulViewModel)
                }
            }
            .simultaneousGesture(DragGesture(minimumDistance: 0)
                .updating($galaxyTouched) { _, touched, _ in touched = true })
            UnderlineTabs(options: Visualization.allCases, selection: $visualization) { $0.rawValue }
            soulControlsRow
            LazyVGrid(
                columns: [GridItem(.flexible(), spacing: Spacing.cardGap), GridItem(.flexible())],
                spacing: Spacing.cardGap
            ) {
                StatCard(value: "\(soulViewModel.stars)", label: "stars", systemImage: "sparkles")
                StatCard(value: (soulViewModel.payload?.stats.totalWords ?? 0).formatted(),
                         label: "total words")
            }
        }
        .fullScreenCover(isPresented: $showSoulFullScreen) {
            if visualization == .map {
                VStack {
                    HStack {
                        Text("Map").font(.headline)
                        Spacer()
                        Button("Done") { showSoulFullScreen = false }
                    }.padding()
                    mapPanel
                    Text("Drag to rotate or pan. Pinch to zoom. Tap a point to inspect it. Solid lines show references. Dashed lines show similar entries.")
                        .font(.caption).padding()
                }.background(Color.appBackground)
            } else {
                SoulFullScreenView(points: soulViewModel.payload?.constellation.points ?? []) {
                    showSoulFullScreen = false
                }
            }
        }
        .task { await soulViewModel.load() }
        .task(id: isActiveTab ? refreshID : nil) {
            guard isActiveTab else { return }
            let force = refreshID != lastRefresh
            lastRefresh = refreshID
            await mapModel.load(router: vaultRouter, ai: ai, refresh: force)
        }
    }

    private var mapPanel: some View {
        HomeMapPanel(model: mapModel, expand: showSoulFullScreen ? nil : { showSoulFullScreen = true }, refresh: { refreshID += 1 }) { item in
            showSoulFullScreen = false
            if let chat = item.chat { path.append(chat) }
            else { path.append(JournalDetailRoute(entryId: item.id)) }
        }
    }

    /// Below the galaxy: wallet address + BaseScan link (left), full-screen button
    /// (right). Shows the custodial wallet as soon as it is provisioned — before
    /// and independent of minting — and upgrades the link to the NFT once minted.
    private var soulControlsRow: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            // Full wallet address on its own line — fully visible (scales down on
            // narrow devices rather than truncating), long-press to copy.
            if let wallet = soulViewModel.payload?.walletAddress {
                Text(wallet)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .textSelection(.enabled)
                // Public / on-chain disclosure (privacy).
                Text("Public on Base: shows your first name + journaling stats on-chain.")
                    .font(.system(size: 10))
                    .foregroundStyle(Color.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .center, spacing: Spacing.m) {
                // Once minted, link to the NFT token page; before that, link to the
                // wallet's BaseScan address page so there's always a BaseScan link.
                if let url = soulViewModel.payload?.nft?.explorerURL {
                    basescanLink("View NFT on BaseScan", url: url)
                } else if let url = soulViewModel.payload?.walletExplorerURL {
                    basescanLink("View Wallet on BaseScan", url: url)
                }
                Spacer(minLength: 0)
                if visualization == .constellation {
                    Button {
                        showSoulFullScreen = true
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Color.textPrimary)
                            .padding(10)
                            .background(RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous).fill(Color.cardBackground))
                    }
                    .accessibilityLabel("Open full-screen \(visualization.rawValue)")
                }
            }
        }
    }

    /// A small amber "open in BaseScan" link with a trailing arrow glyph.
    private func basescanLink(_ title: String, url: URL) -> some View {
        Link(destination: url) {
            HStack(spacing: 3) {
                Text(title)
                Image(systemName: "arrow.up.right")
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Color.accentWarm)
        }
    }

    // MARK: - Daily prompt hero

    @ViewBuilder
    private var promptCard: some View {
        switch viewModel.promptState {
        case .loading:
            promptLoadingCard
        case .loaded:
            DailyPromptCarousel(
                prompts: viewModel.displayedPrompts,
                onStart: { onPrompt(CreateEntryRequest(promptText: $0.entryPrompt)) },
                onTalk: { onPrompt(CreateEntryRequest(promptText: $0.entryPrompt, startWithAudio: true)) }
            )
            .task { await viewModel.refreshPromptDay() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                Task { await viewModel.refreshPromptDay() }
            }
            .onReceive(Timer.publish(every: 60, on: .main, in: .common).autoconnect()) { _ in
                Task { await viewModel.refreshPromptDay() }
            }
        }
    }

    /// Placeholder treatment while today's prompt is generated.
    private var promptLoadingCard: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack(spacing: Spacing.s) {
                ProgressView()
                    .tint(Color.accentWarm)
                Text("Preparing today's prompt…")
                    .font(.promptQuoteCompact)
                    .foregroundStyle(Color.textSecondary)
            }
            .frame(minHeight: 60, alignment: .leading)
        }
        .padding(.vertical, Spacing.cardPaddingV)
        .padding(.horizontal, Spacing.cardPaddingH)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: CornerRadius.xLarge, style: .continuous)
                .fill(Color.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: CornerRadius.xLarge, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color.accentWarm.opacity(0.20),
                                    Color.accentWarm.opacity(0.04),
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                )
        )
        .accessibilityLabel("Preparing today's prompt")
    }

    // MARK: - Daily Reflections carousel

    private var reflectionsScroll: some View {
        DailyReflectionsScrollView(
            repository: dailyReports,
            ai: ai,
            today: viewModel.todayKeyPublic,
            goalMet: viewModel.goalMet,
            failedReports: failedReports,
            onTapToday: { viewModel.showReport = true }
        )
    }

    // MARK: - Stats

    @ViewBuilder
    private var statsRow: some View {
        GoalProgressCard(
            current: viewModel.goalProgressWords,
            target: viewModel.goalTarget,
            fraction: viewModel.goalFraction,
            label: viewModel.goalProgressLabel,
            isMet: viewModel.goalMet
        )
        .redacted(reason: viewModel.profile == nil ? .placeholder : [])
    }

    // MARK: - Recent entries

    @ViewBuilder
    private var recentSection: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            SectionHeader(title: "Recent entries")

            switch viewModel.recentEntries {
            case nil where viewModel.listItems?.isEmpty != false:
                skeletonRows
            case .some(let entries) where entries.isEmpty && viewModel.listItems?.isEmpty != false:
                EmptyStateView(
                    systemImage: "book.closed",
                    title: "No entries yet",
                    message: "Your journal is waiting for its first page. Capture a thought, a moment, or a voice note.",
                    actionTitle: "Write your first entry",
                    action: { onStartJournaling(viewModel.currentPromptText) }
                )
            case .some, nil:
                ForEach(viewModel.listItems ?? []) { item in
                    switch item {
                    case .entry(let entry):
                        NavigationLink(value: JournalDetailRoute(entryId: entry.id)) {
                            EntryRow(entry: entry, showsTime: false, media: media)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            if entry.processingStatus == .failed, let onRetryProcessing {
                                Button {
                                    onRetryProcessing(entry.id)
                                } label: {
                                    Label("Retry", systemImage: "arrow.clockwise")
                                }
                            }
                        }
                    case .draft(let draft):
                        if draft.handedOff {
                            LocalSavedEntryRow(draft: draft, store: drafts)
                        } else {
                            Button { onResumeDraft(draft.draftId) } label: {
                                DraftRow(draft: draft)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button(role: .destructive) {
                                    viewModel.discardDraft(draft.draftId)
                                } label: {
                                    Label("Discard", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
                showMoreRow
            }
        }
    }

    /// Redacted EntryRow placeholders while the first emission is in flight.
    private var skeletonRows: some View {
        ForEach(0..<3, id: \.self) { _ in
            EntryRow(entry: .skeletonPlaceholder)
                .redacted(reason: .placeholder)
        }
        .accessibilityHidden(true)
    }

    private var showMoreRow: some View {
        Button(action: onShowMore) {
            HStack {
                Text("Show more")
                    .font(.uiBody.weight(.semibold))
                    .foregroundStyle(Color.accentWarm)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.accentWarm)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Show more entries")
        .accessibilityHint("Opens the Journal tab")
    }
}

// MARK: - Previews

#Preview("Light") {
    HomePreview()
}

#Preview("Dark") {
    HomePreview()
        .preferredColorScheme(.dark)
}

private struct HomePreview: View {
    var body: some View {
        HomeView(
            journals: MockJournalRepository(),
            profiles: MockProfileRepository(),
            ai: MockAIService(),
            soul: MockSoulService(),
            media: MockMediaUploader(),
            dailyReports: MockDailyReportRepository(),
            failedReports: FailedReportStore(auth: MockAuthService(signedIn: true), directory: FileManager.default.temporaryDirectory),
            activity: AppActivityMonitor(),
            drafts: DraftStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("PreviewDrafts")),
            onStartJournaling: { _ in },
            onShowMore: {},
            onPrompt: { _ in },
            onResumeDraft: { _ in }
        )
        .environmentObject(AppServices.mocks())
    }
}
