import SwiftUI

private struct ActiveTabKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    var isActiveTab: Bool {
        get { self[ActiveTabKey.self] }
        set { self[ActiveTabKey.self] = newValue }
    }
}

/// Root navigation shell: switches between tabs above the custom
/// bottom bar, presents the Create flow from the raised "+" button, and
/// hides the bar while the keyboard is visible.
struct RootView: View {

    @EnvironmentObject private var services: AppServices

    /// Lets full-screen children (the chat conversation) hide the tab bar.
    @StateObject private var chrome = AppChrome()

    /// Re-arms the smart daily reminder on goal progress, foreground, settings.
    @StateObject private var reminders = ReminderCoordinator()

    /// Generates and arms the AI encouragement notifications. Built in `.task`
    /// rather than as a `@StateObject` because it needs `services`, which is not
    /// available at init time.
    @State private var encouragements: EncouragementCoordinator?
    @Environment(\.scenePhase) private var scenePhase

    @State private var visited: Set<AppTab> = [.home]
    @State private var selectedTab: AppTab = .home
    @State private var returnTab: AppTab = .home
    /// Bumped per tab on each tab bar tap; the tab's stack pops to its first page.
    @State private var tabResetTokens: [AppTab: Int] = [:]
    @State private var createRequest: CreateEntryRequest?
    @State private var journalChatRequest: JournalChatRequest?
    @ObservedObject private var mirrorRouter = MirrorRouter.shared
    @State private var mapRequest: UUID?
    @State private var mirrorRoute: MirrorRoute?
    @State private var isKeyboardVisible = false
    @State private var editorVisible = false
    @State private var pendingSaveResult: Bool?
    @State private var toastMessage: String?
    @State private var saveSucceeded = false
    /// Latest profile snapshot, used to re-arm the reminder on scene-active.
    @State private var latestProfile: UserProfile?

    private struct MirrorRoute: Identifiable { let id: String }

    /// A sheet can't present over a full-screen cover, so a tap that lands
    /// mid-Create or mid-chat waits until that cover closes.
    private var canPresentMirror: Bool { createRequest == nil && journalChatRequest == nil }

    private func presentPendingMirror() {
        guard canPresentMirror, let id = mirrorRouter.pendingMirrorId else { return }
        mirrorRouter.pendingMirrorId = nil
        if id == "widget-timeline" {
            mirrorRoute = nil
            selectedTab = .home
            mapRequest = UUID()
            return
        }
        mirrorRoute = MirrorRoute(id: id)
    }

    private func showSaveResult(_ success: Bool) {
        guard !editorVisible else {
            pendingSaveResult = success
            return
        }
        saveSucceeded = success
        toastMessage = success ? "Entry saved" : "Couldn’t finish saving. Reopen the draft to retry."
    }

    /// A cover's onDismiss fires after UIKit has finished dismissing it, so a
    /// presentation started here is not dropped mid-dismissal.
    private func presentPendingAfterCover() {
        presentPendingMirror()
        presentPendingChat()
    }

    private func presentPendingChat() {
        guard mirrorRouter.pendingChat != nil else { return }
        if mirrorRoute != nil { mirrorRoute = nil; return } // the sheet's onDismiss presents it
        guard createRequest == nil, journalChatRequest == nil, let chat = mirrorRouter.pendingChat else { return }
        mirrorRouter.pendingChat = nil
        journalChatRequest = chat
    }

    var body: some View {
        ZStack {
            Color.appBackground
                .ignoresSafeArea()

            // Visited tabs stay mounted so scroll positions and NavigationStack
            // paths survive tab switches; only the selected one is visible.
            tabContent(for: .home) {
                HomeView(
                    mapRequest: $mapRequest,
                    vaultRouter: services.vaultRouter,
                    speech: services.speech,
                    journals: services.journals,
                    profiles: services.profiles,
                    ai: services.ai,
                    soul: services.soul,
                    media: services.media,
                    dailyReports: services.dailyReports,
                    failedReports: services.failedReports,
                    activity: services.activity,
                    drafts: services.drafts,
                    chats: services.chats,
                    currentUserId: services.auth.currentUserId,
                    onStartJournaling: { prompt in
                        createRequest = CreateEntryRequest(promptText: prompt)
                    },
                    onShowMore: {
                        selectedTab = .journal
                    },
                    onPrompt: { request in
                        createRequest = request
                    },
                    onResumeDraft: { draftId in
                        createRequest = CreateEntryRequest(resumeDraftId: draftId)
                    },
                    onRetryProcessing: { services.entryProcessor.retry(draftId: $0) }
                )
            }
            tabContent(for: .journal) {
                JournalListView(
                    journals: services.journals,
                    profiles: services.profiles,
                    ai: services.ai,
                    media: services.media,
                    drafts: services.drafts,
                    currentUserId: services.auth.currentUserId,
                    onPrompt: { request in
                        createRequest = request
                    },
                    onRetryProcessing: { services.entryProcessor.retry(draftId: $0) }
                )
            }
            tabContent(for: .chats) {
                ChatListView(
                    chats: services.chats,
                    ai: services.ai,
                    speech: services.speech,
                    voice: services.voice,
                    credits: services.credits,
                    journals: services.journals,
                    profiles: services.profiles,
                    media: services.media
                )
            }
            // Discard decrypted artwork when leaving Art. Reopen against the
            // current vault so newly generated and deleted reports are reflected.
            if selectedTab == .art {
                ArtFeedView(repository: services.dailyReports) { selectedTab = returnTab }
                    .id(services.auth.currentUserId)
            }
            tabContent(for: .settings) {
                SettingsView(
                    auth: services.auth,
                    profiles: services.profiles,
                    subscriptions: services.subscriptions,
                    credits: services.credits,
                    media: services.media,
                    speech: services.speech,
                    reminders: reminders,
                    leaderboard: services.leaderboard,
                    ai: services.ai,
                    soul: services.soul,
                    encouragements: encouragements,
                    onResumeDraft: { draftId in
                        selectedTab = .home
                        createRequest = CreateEntryRequest(resumeDraftId: draftId)
                    },
                    onPrompt: { request in
                        createRequest = request
                    }
                )
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if isTabBarVisible {
                AppTabBar(
                    selectedTab: $selectedTab,
                    onCreateTapped: { createRequest = CreateEntryRequest() },
                    onTabTapped: { tabResetTokens[$0, default: 0] += 1 }
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .environmentObject(chrome)
        .environmentObject(reminders)
        .observingKeyboard(isVisible: $isKeyboardVisible)
        .onChange(of: selectedTab) { previous, tab in
            if tab == .art { returnTab = previous }
            visited.insert(tab)
            services.activity.setOnHomeTab(tab == .home)
        }
        .onAppear { services.activity.setOnHomeTab(selectedTab == .home) }
        .fullScreenCover(item: $createRequest, onDismiss: {
            editorVisible = false
            if let result = pendingSaveResult {
                pendingSaveResult = nil
                showSaveResult(result)
            }
            presentPendingAfterCover()
        }) { request in
            CreateEntryView(
                request: request,
                services: services,
                onSaveFinished: showSaveResult
            )
            .onAppear { editorVisible = true }
            .tracksInterruptionSurface(services.activity)
            .allowancePrompts(services.allowance, auth: services.auth)
        }
        .toast(message: $toastMessage, duration: saveSucceeded ? .seconds(1.8) : .seconds(5),
               symbol: saveSucceeded ? "checkmark.circle.fill" : "exclamationmark.circle",
               bottomInset: AppTabBar.scrollBottomPadding)
        .fullScreenCover(item: $journalChatRequest, onDismiss: presentPendingAfterCover) { request in
            switch request.kind {
            case .text:
                JournalTextChatCover(
                    request: request,
                    chats: services.chats,
                    ai: services.ai,
                    speech: services.speech
                )
                .tracksInterruptionSurface(services.activity)
                .allowancePrompts(services.allowance, auth: services.auth)
            case .voice:
                VoiceCallView(
                    voice: services.voice,
                    chats: services.chats,
                    credits: services.credits,
                    journalId: request.journalId,
                    journalTitle: request.journalTitle,
                    mirrorId: request.mirrorId,
                    onViewTranscript: { _ in journalChatRequest = nil },
                    onInsufficientCredits: { journalChatRequest = nil }
                )
                .tracksInterruptionSurface(services.activity)
                .allowancePrompts(services.allowance, auth: services.auth)
            }
        }
        .sheet(item: $mirrorRoute, onDismiss: presentPendingChat) { route in
            if route.id == "widget-map" {
                JournalConstellationView(journals: services.journals, profiles: services.profiles,
                    ai: services.ai, media: services.media,
                    onPrompt: { mirrorRoute = nil; createRequest = $0 },
                    onRetryProcessing: { services.entryProcessor.retry(draftId: $0) })
            } else {
                NavigationStack {
                    Group {
                        if route.id == "widget-history" {
                            DailyMessagesHistoryView(repository: services.encouragements)
                        } else {
                            MirrorDayView(id: route.id, repository: services.encouragements)
                        }
                    }
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("Done") { mirrorRoute = nil }.foregroundStyle(Color.accentWarm)
                        }
                    }
                }
                .presentationCornerRadius(CornerRadius.xLarge)
                .presentationBackground(Color.appBackground)
            }
        }
        // The paywall or the allowance screen for a refused call. A sheet cannot
        // rise from under a cover, so each cover above carries its own copy and
        // this one stands down while a cover or the Mirror sheet is up.
        .allowancePrompts(
            services.allowance, auth: services.auth,
            isActive: createRequest == nil && journalChatRequest == nil && mirrorRoute == nil
        )
        .task {
            // This view is rebuilt per account: drop the previous account's numbers.
            services.allowance.reset()
            await refreshAllowance()
        }
        .onAppear(perform: presentPendingMirror)
        .onChange(of: mirrorRouter.pendingMirrorId) { _, _ in presentPendingMirror() }
        .onChange(of: mirrorRouter.pendingChat?.id) { _, _ in presentPendingChat() }
        .task {
            if encouragements == nil {
                encouragements = EncouragementCoordinator(
                    ai: services.ai,
                    repository: services.encouragements
                )
            }
            // Re-arm whenever the profile changes (goal progress, timezone).
            for await profile in services.profiles.profile() {
                latestProfile = profile
                await reminders.refresh(profile: profile)
                if let profile {
                    await encouragements?.runCycle(profile: profile)
                    Task { await MirrorWidgetSync.refresh(services, profile: profile) }
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // Self-heal after a fired notification or a day rollover.
            if phase == .active {
                Task { await reminders.refresh(profile: latestProfile) }
                // Catch-up path: iOS may run the 5 AM background refresh late or
                // not at all, so every foreground re-runs the (idempotent) cycle.
                Task {
                    if let latestProfile { await encouragements?.runCycle(profile: latestProfile) }
                    await MirrorWidgetSync.refresh(services, profile: latestProfile)
                }
                // Legacy accounts only. Vault extraction runs on save or from Memory.
                Task { await services.catchUpLegacyMemory() }
                services.drafts.reload()
                Task { await refreshAllowance() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .encouragementRefreshRequested)) { _ in
            if let latestProfile {
                Task {
                    await encouragements?.runCycle(profile: latestProfile)
                    await MirrorWidgetSync.refresh(services, profile: latestProfile)
                }
            }
            Task { await services.catchUpLegacyMemory() }
        }
    }

    /// Reads the monthly AI allowance and the Max products. Silent: a
    /// failure only hides the meter.
    private func refreshAllowance() async {
        await services.allowance.refresh()
        await services.allowance.loadProducts()
    }

    /// True whenever the custom bottom navigation bar is shown over tab content.
    private var isTabBarVisible: Bool {
        selectedTab != .art && !isKeyboardVisible && !chrome.tabBarHidden
    }

    /// Keeps a tab's view in the hierarchy while hiding it when unselected,
    /// preserving per-tab state (scroll offsets, navigation paths), and applies
    /// a systematized bottom scroll margin so the bottom navigation bar and its
    /// raised "+" button never cover scrolled content in root or pushed views.
    @ViewBuilder
    private func tabContent<Content: View>(
        for tab: AppTab,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let isSelected = selectedTab == tab
        let bottomMargin: CGFloat = isTabBarVisible ? AppTabBar.scrollBottomPadding : 0
        return Group {
            if isSelected || visited.contains(tab) { content() }
        }
            .environment(\.isActiveTab, isSelected)
            .environment(\.tabResetToken, tabResetTokens[tab, default: 0])
            .contentMargins(.bottom, bottomMargin, for: .scrollContent)
            .opacity(isSelected ? 1 : 0)
            .allowsHitTesting(isSelected)
            .accessibilityHidden(!isSelected)
    }
}

// MARK: - Previews

#Preview("Light") {
    RootView()
        .environmentObject(AppServices.mocks())
}

#Preview("Dark") {
    RootView()
        .environmentObject(AppServices.mocks())
        .preferredColorScheme(.dark)
}
