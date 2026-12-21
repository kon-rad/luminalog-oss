import SwiftUI

private struct ActiveTabKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    var isActiveTab: Bool {
        get { self[ActiveTabKey.self] }
        set { self[ActiveTabKey.self] = newValue }
    }
}

/// Native macOS desktop navigation shell: `NavigationSplitView` sidebar mapping
/// 1:1 to all four iOS tabs (Home, Journal, Chats, Menu/Settings) plus a
/// prominent "+ New Entry" action and native sheets for entry creation, chats,
/// live voice calls, and Mirror Echoes.
struct MacRootView: View {

    @EnvironmentObject private var services: AppServices
    @StateObject private var chrome = AppChrome()
    @StateObject private var reminders = ReminderCoordinator()
    @State private var encouragements: EncouragementCoordinator?
    @Environment(\.scenePhase) private var scenePhase

    @State private var visited: Set<AppTab> = [.home]
    @State private var selectedTab: AppTab = .home
    @State private var tabResetTokens: [AppTab: Int] = [:]
    @State private var createRequest: CreateEntryRequest?
    @State private var journalChatRequest: JournalChatRequest?
    @ObservedObject private var mirrorRouter = MirrorRouter.shared
    @State private var mirrorRoute: MirrorRoute?
    @State private var toastMessage: String?
    @State private var latestProfile: UserProfile?
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    private var onStartJournalChat: (String, String, ChatKind) -> Void {
        { journalId, journalTitle, kind in
            journalChatRequest = JournalChatRequest(journalId: journalId, journalTitle: journalTitle, kind: kind)
        }
    }

    private struct MirrorRoute: Identifiable { let id: String }

    private var canPresentMirror: Bool { createRequest == nil && journalChatRequest == nil }

    private func presentPendingMirror() {
        guard canPresentMirror, let id = mirrorRouter.pendingMirrorId else { return }
        mirrorRouter.pendingMirrorId = nil
        mirrorRoute = MirrorRoute(id: id)
    }

    private func presentPendingAfterCover() {
        presentPendingMirror()
        presentPendingChat()
    }

    private func presentPendingChat() {
        guard mirrorRouter.pendingChat != nil else { return }
        if mirrorRoute != nil { mirrorRoute = nil; return }
        guard createRequest == nil, journalChatRequest == nil, let chat = mirrorRouter.pendingChat else { return }
        mirrorRouter.pendingChat = nil
        journalChatRequest = chat
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar
        } detail: {
            detailContent
        }
        .navigationSplitViewStyle(.balanced)
        .background(Color.appBackground)
        .environmentObject(chrome)
        .environmentObject(reminders)
        .onChange(of: selectedTab) { _, tab in
            visited.insert(tab)
            services.activity.setOnHomeTab(tab == .home)
        }
        .onAppear { services.activity.setOnHomeTab(selectedTab == .home) }
        .sheet(item: $createRequest, onDismiss: presentPendingAfterCover) { request in
            CreateEntryView(
                request: request,
                services: services,
                onSaveStarted: { toastMessage = "Journal entry saved" }
            )
            .frame(minWidth: 740, idealWidth: 860, minHeight: 580, idealHeight: 680)
            .tracksInterruptionSurface(services.activity)
        }
        .toast(message: $toastMessage)
        .sheet(item: $journalChatRequest, onDismiss: presentPendingAfterCover) { request in
            Group {
                switch request.kind {
                case .text:
                    JournalTextChatCover(
                        request: request,
                        chats: services.chats,
                        ai: services.ai,
                        speech: services.speech
                    )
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
                }
            }
            .frame(minWidth: 720, idealWidth: 840, minHeight: 560, idealHeight: 680)
            .tracksInterruptionSurface(services.activity)
        }
        .sheet(item: $mirrorRoute, onDismiss: presentPendingChat) { route in
            NavigationStack {
                MirrorDetailView(id: route.id, repository: services.encouragements)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { mirrorRoute = nil }.foregroundStyle(Color.accentWarm)
                        }
                    }
            }
            .frame(minWidth: 520, minHeight: 460)
            .presentationBackground(Color.appBackground)
        }
        .onAppear(perform: presentPendingMirror)
        .onChange(of: mirrorRouter.pendingMirrorId) { _, _ in presentPendingMirror() }
        .onChange(of: mirrorRouter.pendingChat?.id) { _, _ in presentPendingChat() }
        .onReceive(NotificationCenter.default.publisher(for: .encouragementRefreshRequested)) { _ in
            Task {
                if let profile = latestProfile {
                    await encouragements?.runCycle(profile: profile)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .macNewEntryRequested)) { _ in
            if createRequest == nil { createRequest = CreateEntryRequest() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .macSelectTabRequested)) { note in
            if let tab = note.object as? AppTab {
                if selectedTab == tab {
                    tabResetTokens[tab, default: 0] += 1
                } else {
                    selectedTab = tab
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .macFocusSearchRequested)) { _ in
            selectedTab = .journal
        }
        .task {
            if encouragements == nil {
                encouragements = EncouragementCoordinator(
                    ai: services.ai,
                    repository: services.encouragements
                )
            }
            for await profile in services.profiles.profile() {
                latestProfile = profile
                await reminders.refresh(profile: profile)
                if let profile { await encouragements?.runCycle(profile: profile) }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await reminders.refresh(profile: latestProfile) }
                if let profile = latestProfile {
                    Task { await encouragements?.runCycle(profile: profile) }
                }
            }
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack(spacing: Spacing.s) {
                Image("LogoIcon")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 28, height: 28)
                    .clipShape(RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous))
                Text("Argo")
                    .font(.system(.title3, design: .serif).weight(.semibold))
                    .foregroundStyle(Color.textPrimary)
                Spacer()
            }
            .padding(.horizontal, Spacing.m)
            .padding(.top, Spacing.m)

            Button {
                createRequest = CreateEntryRequest()
            } label: {
                HStack(spacing: Spacing.s) {
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .bold))
                    Text("New Entry")
                        .font(.uiBody.weight(.semibold))
                    Spacer()
                    Text("⌘N")
                        .font(.captionText)
                        .opacity(0.8)
                }
                .foregroundStyle(Color.onAccent)
                .padding(.horizontal, Spacing.m)
                .frame(maxWidth: .infinity, minHeight: 38)
                .background(
                    RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous)
                        .fill(Color.accentWarm)
                )
            }
            .buttonStyle(.plain)
            .padding(.horizontal, Spacing.m)
            .accessibilityLabel("Create new journal entry")

            VStack(spacing: Spacing.xs) {
                ForEach(AppTab.allCases) { tab in
                    sidebarRow(for: tab)
                }
            }
            .padding(.horizontal, Spacing.s)

            Spacer()

            if let name = latestProfile?.displayName, !name.isEmpty {
                HStack(spacing: Spacing.s) {
                    Circle()
                        .fill(Color.accentTint)
                        .frame(width: 24, height: 24)
                        .overlay {
                            Text(String(name.prefix(1)).uppercased())
                                .font(.captionText.weight(.semibold))
                                .foregroundStyle(Color.accentText)
                        }
                    Text(name)
                        .font(.captionText.weight(.medium))
                        .foregroundStyle(Color.textSecondary)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, Spacing.m)
                .padding(.bottom, Spacing.m)
            }
        }
        .frame(minWidth: 210, idealWidth: 230, maxWidth: 260)
        .background(Color.secondaryBackground)
    }

    private func sidebarRow(for tab: AppTab) -> some View {
        let isSelected = selectedTab == tab
        return Button {
            if selectedTab == tab {
                tabResetTokens[tab, default: 0] += 1
            } else {
                selectedTab = tab
            }
        } label: {
            HStack(spacing: Spacing.s) {
                Image(systemName: tab.systemImage)
                    .font(.system(size: 15, weight: isSelected ? .semibold : .regular))
                    .frame(width: 22)
                Text(tab.title)
                    .font(.uiBody.weight(isSelected ? .semibold : .regular))
                Spacer()
            }
            .foregroundStyle(isSelected ? Color.accentText : Color.textPrimary)
            .padding(.horizontal, Spacing.s)
            .frame(maxWidth: .infinity, minHeight: 36)
            .background(
                RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous)
                    .fill(isSelected ? Color.accentTint : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Detail Content

    private var detailContent: some View {
        ZStack {
            Color.appBackground
                .ignoresSafeArea()

            tabContent(for: .home) {
                HomeView(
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
                    onRetryProcessing: { services.entryProcessor.retry(draftId: $0) },
                    onStartJournalChat: onStartJournalChat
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
                    onRetryProcessing: { services.entryProcessor.retry(draftId: $0) },
                    onStartJournalChat: onStartJournalChat
                )
            }
            tabContent(for: .chats) {
                ChatListView(
                    chats: services.chats,
                    ai: services.ai,
                    speech: services.speech,
                    voice: services.voice,
                    credits: services.credits,
                    api: services.api,
                    journals: services.journals,
                    profiles: services.profiles,
                    media: services.media
                )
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
        .frame(minWidth: 640, minHeight: 540)
    }

    @ViewBuilder
    private func tabContent<Content: View>(for tab: AppTab, @ViewBuilder content: () -> Content) -> some View {
        if visited.contains(tab) {
            let active = (selectedTab == tab)
            content()
                .environment(\.tabResetToken, tabResetTokens[tab, default: 0])
                .environment(\.isActiveTab, active)
                .opacity(active ? 1 : 0)
                .allowsHitTesting(active)
                .accessibilityHidden(!active)
                .zIndex(active ? 1 : 0)
        }
    }
}
