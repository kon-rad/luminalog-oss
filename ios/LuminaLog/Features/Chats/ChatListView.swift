import SwiftUI

/// Route into one conversation (text chat or voice transcript).
struct ChatRoute: Hashable {
    let chatId: String
    let kind: ChatKind
    let title: String
    let journalTitle: String?

    let isNew: Bool

    init(chat: Chat, isNew: Bool = false) {
        self.isNew = isNew
        chatId = chat.id
        kind = chat.kind
        title = ChatListViewModel.displayTitle(for: chat)
        journalTitle = chat.journalTitle
    }
}

/// Chats tab (design §6): history of conversations with the AI companion,
/// a new-chat menu (text or voice), and swipe-to-delete.
struct ChatListView: View {

    @StateObject private var viewModel: ChatListViewModel

    /// Controls the root tab bar — hidden while any conversation is open.
    @EnvironmentObject private var services: AppServices
    @EnvironmentObject private var chrome: AppChrome

    // Retained for navigation destinations and the voice call screen.
    private let chats: ChatRepository
    private let ai: AIService
    private let speech: SpeechTranscriber
    private let voice: VoiceCallService
    private let credits: CreditService
    /// Used by the voice-call detail view to fetch a signed recording URL.
    /// Optional so previews/mocks can omit it (audio then shows as unavailable).
    private let api: ProxyAPIClient?
    private let journals: JournalRepository
    private let profiles: ProfileRepository
    private let media: MediaUploader
    private let voiceRecordingImporter: VoiceRecordingImporter?

    @State private var showingModels = false
    @State private var path = NavigationPath()
    @State private var isVoiceCallPresented = false
    @State private var isCreditsPresented = false
    @State private var pendingVoiceJournalId: String? = nil
    @State private var pendingVoiceJournalTitle: String? = nil

    init(
        chats: ChatRepository,
        ai: AIService,
        speech: SpeechTranscriber,
        voice: VoiceCallService,
        credits: CreditService,
        api: ProxyAPIClient? = nil,
        journals: JournalRepository,
        profiles: ProfileRepository,
        media: MediaUploader,
        voiceRecordingImporter: VoiceRecordingImporter? = nil
    ) {
        _viewModel = StateObject(wrappedValue: ChatListViewModel(chats: chats))
        self.chats = chats
        self.ai = ai
        self.speech = speech
        self.voice = voice
        self.credits = credits
        self.api = api
        self.journals = journals
        self.profiles = profiles
        self.media = media
        self.voiceRecordingImporter = voiceRecordingImporter
    }

    var body: some View {
        NavigationStack(path: $path) {
            content
                .overlay(alignment: .bottomTrailing) {
                    // The empty state surfaces its own centered start buttons, so
                    // the floating actions only appear once conversations exist.
                    if !(viewModel.hasLoaded && viewModel.chats.isEmpty) {
                        floatingActions
                    }
                }
                .background(Color.appBackground.ignoresSafeArea())
                .safeAreaInset(edge: .top, spacing: 0) {
                    if let uid = services.auth.currentUserId {
                        LocalSyncSummary(status: services.localChatSync, accountID: uid)
                    }
                }
                .alert("Couldn’t start chat", isPresented: Binding(
                    get: { viewModel.creationError != nil }, set: { if !$0 { viewModel.creationError = nil } }
                )) {
                    if DevFlags.aiSettings, case .local = services.localModels.selection {
                        Button("Manage local models") { showingModels = true }
                    }
                    Button("OK") {}
                } message: { Text(viewModel.creationError ?? "") }
                .navigationTitle("Chats")
                .navigationBarTitleDisplayMode(.inline)
                .navigationDestination(for: ChatRoute.self) { route in
                    if route.kind == .voice {
                        VoiceCallDetailView(chatId: route.chatId, repository: chats, media: media, importer: voiceRecordingImporter)
                    } else {
                        ChatView(
                            chatId: route.chatId,
                            kind: route.kind,
                            title: route.title,
                            journalTitle: route.journalTitle,
                            isNew: route.isNew,
                            chats: chats,
                            ai: ai,
                            speech: speech
                        )
                    }
                }
                .navigationDestination(for: JournalDetailRoute.self) { route in
                    JournalDetailView(
                        entryId: route.entryId,
                        journals: journals,
                        profiles: profiles,
                        ai: ai,
                        media: media,
                        onPrompt: { _ in },
                        onStartJournalChat: { journalId, journalTitle, kind in
                            if kind == .voice {
                                pendingVoiceJournalId = journalId
                                pendingVoiceJournalTitle = journalTitle
                                isVoiceCallPresented = true
                            } else {
                                Task {
                                    guard let chat = await viewModel.startTextChat(journalId: journalId, journalTitle: journalTitle, localConversations: services.localConversations) else { return }
                                    path.append(ChatRoute(chat: chat, isNew: true))
                                }
                            }
                        }
                    )
                }
        }
        .task {
            await viewModel.start()
        }
        .onChange(of: path.isEmpty) { _, isEmpty in
            withAnimation(.easeOut(duration: 0.2)) {
                chrome.tabBarHidden = !isEmpty
            }
        }
        .onDisappear {
            chrome.tabBarHidden = false
        }
        .sheet(isPresented: $showingModels) { LocalModelsSheet(manager: services.localModels) }
        .fullScreenCover(isPresented: $isVoiceCallPresented, onDismiss: {
            pendingVoiceJournalId = nil
            pendingVoiceJournalTitle = nil
        }) {
            VoiceCallView(
                voice: voice,
                chats: chats,
                credits: credits,
                journalId: pendingVoiceJournalId,
                journalTitle: pendingVoiceJournalTitle,
                onViewTranscript: { chat in
                    isVoiceCallPresented = false
                    path.append(ChatRoute(chat: chat))
                },
                onInsufficientCredits: {
                    if VoiceCreditPolicy.isEnabled { isCreditsPresented = true }
                }
            )
        }
        .sheet(isPresented: $isCreditsPresented) {
            if VoiceCreditPolicy.isEnabled { CreditsView(credits: credits) }
        }
    }

    // MARK: - Content states

    @ViewBuilder
    private var content: some View {
        if !viewModel.hasLoaded {
            skeletonList
        } else if viewModel.chats.isEmpty {
            emptyState
        } else {
            chatList
        }
    }

    /// List row insets: vertical from the card padding, horizontal from the screen margin.
    private static var rowInsets: EdgeInsets {
        EdgeInsets(top: Spacing.cardPaddingV, leading: Spacing.screenMargin,
                   bottom: Spacing.cardPaddingV, trailing: Spacing.screenMargin)
    }

    private var chatList: some View {
        List {
            ForEach(viewModel.chats) { chat in
                NavigationLink(value: ChatRoute(chat: chat)) {
                    ChatRow(chat: chat, repository: chats)
                }
                .listRowBackground(Color.appBackground)
                .listRowInsets(Self.rowInsets)
                .listRowSeparatorTint(Color.line)
                .alignmentGuide(.listRowSeparatorLeading) { _ in Spacing.screenMargin + 32 + Spacing.s }
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button(role: .destructive) {
                        Task { await viewModel.delete(chat) }
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .contentMargins(.bottom, AppTabBar.scrollBottomPadding, for: .scrollContent)
    }

    private var skeletonList: some View {
        List {
            ForEach(0..<4, id: \.self) { _ in
                ChatRow(chat: .skeletonPlaceholder, repository: chats)
                    .redacted(reason: .placeholder)
                    .listRowBackground(Color.appBackground)
                    .listRowInsets(Self.rowInsets)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .contentMargins(.bottom, AppTabBar.scrollBottomPadding, for: .scrollContent)
        .accessibilityHidden(true)
    }

    /// Empty state per design §6: "Talk to your journal" with both start
    /// options surfaced as buttons.
    private var emptyState: some View {
        VStack(spacing: Spacing.m) {
            EmptyStateView(
                systemImage: "bubble.left.and.bubble.right",
                title: "Talk to your journal",
                message: "Your companion has been reading along. Start a conversation about anything on your mind, by text or voice."
            )

            VStack(spacing: Spacing.s) {
                startButton(
                    title: "Start Text Chat",
                    systemImage: "bubble.left.and.text.bubble.right",
                    prominent: true,
                    action: { Task { await startTextChat() } }
                )
                startButton(
                    title: "Start Voice Chat",
                    systemImage: "waveform",
                    prominent: false,
                    action: { isVoiceCallPresented = true }
                )
            }
            .padding(.horizontal, Spacing.xl)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    private func startButton(
        title: String,
        systemImage: String,
        prominent: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.uiBody.weight(.semibold))
                .foregroundStyle(prominent ? Color.onAccent : Color.accentText)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(
                    RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous)
                        .fill(prominent ? Color.accentWarm : Color.accentTint)
                )
        }
        .buttonStyle(.plain)
    }

    // MARK: - New chat

    /// Two stacked floating action buttons (bottom-right), hovering above the
    /// root tab bar: a primary "New chat" (text) and a secondary "New call"
    /// (voice). Replaces the old top-right compose menu.
    private var floatingActions: some View {
        VStack(alignment: .trailing, spacing: Spacing.s) {
            fabButton(
                title: "New chat",
                systemImage: "square.and.pencil",
                prominent: true,
                action: { Task { await startTextChat() } }
            )
            fabButton(
                title: "New call",
                systemImage: "phone.fill",
                prominent: false,
                action: { isVoiceCallPresented = true }
            )
        }
        .padding(.trailing, Spacing.screenMargin)
        // Clear the root tab bar (and its raised "+"): the safe-area inset from
        // RootView doesn't propagate into this NavigationStack, so lift the FABs
        // by the same constant scroll views use, plus a small gap.
        .padding(.bottom, AppTabBar.scrollBottomPadding + Spacing.s)
    }

    private func fabButton(
        title: String,
        systemImage: String,
        prominent: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.uiBody.weight(.semibold))
                .foregroundStyle(prominent ? Color.onAccent : Color.accentText)
                .padding(.horizontal, Spacing.m)
                .padding(.vertical, Spacing.s + Spacing.xs)
                .frame(minHeight: 44)
                .background(
                    RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous)
                        .fill(prominent ? Color.accentWarm : Color.cardBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous)
                        .strokeBorder(Color.line, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }

    private func startTextChat() async {
        guard let chat = await viewModel.startTextChat(localConversations: services.localConversations) else { return }
        path.append(ChatRoute(chat: chat, isNew: true))
    }
}

// MARK: - Row

/// One conversation row: kind icon, title, relative time of last activity.
private struct ChatRow: View {

    let chat: Chat
    let repository: ChatRepository
    @State private var messageCount: Int?

    private var isVoice: Bool { chat.kind == .voice }

    @ScaledMetric(relativeTo: .body) private var iconSize: CGFloat = 32

    var body: some View {
        HStack(spacing: Spacing.s) {
            if let persona = chat.persona {
                ChatPersonaAvatar(name: persona.name, avatarURL: persona.avatarURL, size: iconSize)
            } else {
                Image(systemName: isVoice ? "waveform" : "bubble.left")
                    .font(.system(size: iconSize * 0.45, weight: .medium))
                    .foregroundStyle(isVoice ? Color.tintVoice : Color.accentWarm)
                    .frame(width: iconSize, height: iconSize)
                    .background(
                        Circle().fill((isVoice ? Color.tintVoice : Color.accentWarm).opacity(0.14))
                    )
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(ChatListViewModel.displayTitle(for: chat))
                    .font(.uiBody.weight(.semibold))
                    .foregroundStyle(Color.textPrimary)
                    .lineLimit(1)
                Text(detailLabel)
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)
                if let journalTitle = chat.journalTitle, !journalTitle.isEmpty,
                   let journalId = chat.journalId {
                    NavigationLink(value: JournalDetailRoute(entryId: journalId)) {
                        Label(journalTitle, systemImage: "book.closed")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.accentText)
                            .lineLimit(1)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous)
                                    .fill(Color.accentTint)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }

            Spacer(minLength: 0)

            Text(chat.lastMessageAt.formatted(.relative(presentation: .named)))
                .font(.captionText)
                .foregroundStyle(Color.textSecondary)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .task(id: chat.lastMessageAt) {
            guard !isVoice, chat.userId != "skeleton" else { return }
            messageCount = try? await repository.fetchMessages(chatId: chat.id).count
        }
    }

    private var detailLabel: String {
        if isVoice {
            let seconds = chat.recordingDurationSeconds ?? (chat.endedReason == nil ? nil : chat.lastMessageAt.timeIntervalSince(chat.createdAt))
            guard let seconds, seconds > 0 else { return "Voice call" }
            let total = Int(seconds.rounded())
            return "Voice call · \(total / 60):\(String(format: "%02d", total % 60))"
        }
        guard let messageCount else { return "Text chat" }
        return "\(messageCount) \(messageCount == 1 ? "message" : "messages")"
    }
}

private extension Chat {
    static var skeletonPlaceholder: Chat {
        Chat(userId: "skeleton", kind: .text, title: "Placeholder chat title")
    }
}

// MARK: - Previews

#Preview("Default") {
    ChatListPreview()
}

#Preview("Empty") {
    ChatListPreview(chats: [], messages: [:])
}

#Preview("Dark") {
    ChatListPreview()
        .preferredColorScheme(.dark)
}

private struct ChatListPreview: View {
    var chats: [Chat] = MockData.chats
    var messages: [String: [ChatMessage]] = MockData.chatMessages

    var body: some View {
        let repository = MockChatRepository(chats: chats, messages: messages)
        ChatListView(
            chats: repository,
            ai: MockAIService(),
            speech: MockSpeechTranscriber(),
            voice: MockVoiceCallService(chats: repository),
            credits: MockCreditService(),
            journals: MockJournalRepository(),
            profiles: MockProfileRepository(),
            media: MockMediaUploader()
        )
        .environmentObject(AppChrome())
        .environmentObject(AppServices.mocks())
    }
}
