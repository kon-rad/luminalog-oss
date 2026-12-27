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
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.isActiveTab) private var isActiveTab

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
    private let journals: JournalRepository
    private let profiles: ProfileRepository
    private let media: MediaUploader

    @State private var portraits: [String: JournalCompanion] = [:]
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
        journals: JournalRepository,
        profiles: ProfileRepository,
        media: MediaUploader
    ) {
        _viewModel = StateObject(wrappedValue: ChatListViewModel(chats: chats))
        self.chats = chats
        self.ai = ai
        self.speech = speech
        self.voice = voice
        self.credits = credits
        self.journals = journals
        self.profiles = profiles
        self.media = media
    }

    /// Changes when the user taps this tab's icon; the stack returns to its first page.
    @Environment(\.tabResetToken) private var tabResetToken

    var body: some View {
        NavigationStack(path: $path) {
            content
                .overlay(alignment: .bottomTrailing) {
                    // The empty state surfaces its own centered start buttons, so
                    // the floating actions only appear once conversations exist.
                    if !typeSize.isAccessibilitySize && !(viewModel.hasLoaded && viewModel.chats.isEmpty) {
                        floatingActions
                    }
                }
                .frame(maxWidth: .infinity)
                .background(Color.appBackground.ignoresSafeArea())
                .alert("Couldn’t start chat", isPresented: Binding(
                    get: { viewModel.creationError != nil }, set: { if !$0 { viewModel.creationError = nil } }
                )) {
                    Button("OK") {}
                } message: { Text(viewModel.creationError ?? "") }
                .navigationTitle("Chats")
                .toolbar {
                    if typeSize.isAccessibilitySize && !viewModel.chats.isEmpty {
                        ToolbarItem(placement: .topBarTrailing) {
                            Menu {
                                Button("New chat", systemImage: "square.and.pencil") {
                                    Task { await startTextChat() }
                                }
                                Button("New call", systemImage: "phone.fill") { isVoiceCallPresented = true }
                            } label: {
                                Label("New conversation", systemImage: "square.and.pencil")
                            }
                        }
                    }
                }
                .navigationBarTitleDisplayMode(.inline)
                .navigationDestination(for: ChatRoute.self) { route in
                    if route.kind == .voice {
                        VoiceCallDetailView(chatId: route.chatId, repository: chats, media: media)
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
                                    guard let chat = await viewModel.startTextChat(journalId: journalId, journalTitle: journalTitle) else { return }
                                    path.append(ChatRoute(chat: chat, isNew: true))
                                }
                            }
                        }
                    )
                }
        }
        .onChange(of: tabResetToken) { _, _ in path = NavigationPath() }
        .task(id: isActiveTab) {
            guard isActiveTab else { viewModel.stop(); return }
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
            chatList.frame(maxWidth: 640)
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
                Button { path.append(ChatRoute(chat: chat)) } label: {
                    ChatRow(chat: chat, repository: chats, person: chat.personaId.flatMap { portraits[$0] })
                }
                .buttonStyle(.plain)
                .task(id: isActiveTab) {
                    if isActiveTab { await viewModel.loadMore(after: chat.id) }
                }
                .listRowBackground(Color.appBackground)
                .listRowInsets(Self.rowInsets)
                .listRowSeparator(.hidden)
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button(role: .destructive) {
                        Task { await viewModel.delete(chat) }
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }
        }
        .task(id: Set(viewModel.chats.compactMap(\.personaId))) {
            var ids = Set(viewModel.chats.compactMap(\.personaId)).subtracting(portraits.keys)
            if ids.remove(JournalCompanion.aiCloneId) != nil {
                for await profile in services.profiles.profile() {
                    var url = profile?.photoURL
                    if let raw = url, !["https", "http"].contains(raw.scheme ?? "") {
                        url = try? await services.media.localFileURL(for: raw.absoluteString)
                    }
                    guard !Task.isCancelled else { return }
                    portraits[JournalCompanion.aiCloneId] = .aiClone(profile: profile, avatarURL: url, portraitSummary: nil)
                    break
                }
            }
            guard let api = services.api else { return }
            struct Lookup: Encodable {
                let filter = "Favorites"
                let favorites: [String]
            }
            struct Page: Decodable { let people: [JournalCompanion] }
            while !ids.isEmpty && !Task.isCancelled {
                let batch = Array(ids.prefix(50))
                ids.subtract(batch)
                let page: Page? = try? await api.post(path: "/v1/personas/directory", body: Lookup(favorites: batch))
                guard !Task.isCancelled, let page else { return }
                for person in page.people where batch.contains(person.id) { portraits[person.id] = person }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .contentMargins(.bottom, AppTabBar.scrollBottomPadding, for: .scrollContent)
    }

    private var skeletonList: some View {
        List {
            ForEach(0..<4, id: \.self) { _ in
                ChatRow(chat: .skeletonPlaceholder)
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
        guard let chat = await viewModel.startTextChat() else { return }
        path.append(ChatRoute(chat: chat, isNew: true))
    }
}

// MARK: - Row

/// One conversation row: kind icon, title, relative time of last activity.
struct ChatRow: View {
    let chat: Chat
    var repository: ChatRepository? = nil
    var person: JournalCompanion? = nil
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var count: Int?
    private let size: CGFloat = 52
    private var isVoice: Bool { chat.kind == .voice }

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.s) {
            avatar.frame(width: size, height: size).clipShape(Circle())
            VStack(alignment: .leading, spacing: Spacing.xs) {
                HStack(alignment: .top, spacing: Spacing.xs) {
                    if !typeSize.isAccessibilitySize { name }
                    Spacer(minLength: 0)
                    Text(timestamp).font(.captionText).multilineTextAlignment(.trailing)
                    Image(systemName: "chevron.right").font(.captionText).accessibilityHidden(true)
                }
                if typeSize.isAccessibilitySize { name }
                Label(detailLabel, systemImage: isVoice ? "waveform" : "bubble.left")
                    .font(.captionText)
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
        }
        .foregroundStyle(Color.textSecondary)
        .contentShape(Rectangle())
        .task(id: chat.lastMessageAt) {
            guard !isVoice, let repository else { return }
            count = try? await repository.messageCount(chatId: chat.id)
        }
    }

    private var name: some View {
        Text(person?.name ?? ChatListViewModel.displayTitle(for: chat))
            .font(.uiBody.weight(.semibold)).foregroundStyle(Color.textPrimary)
            .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
    }

    @ViewBuilder private var avatar: some View {
        if let companion = person {
            PersonaPhoto(person: companion, fullSize: nil)
        } else if let id = chat.personaId,
                  let image = UIImage(named: JournalCompanion.assetName(for: id)) {
            Color.clear.overlay { Image(uiImage: image).resizable().scaledToFill() }
        } else {
            Color.accentTint.overlay { Image(systemName: "person.fill").foregroundStyle(Color.accentText) }
        }
    }

    private var timestamp: String {
        let date = chat.lastMessageAt
        let calendar = Calendar.current
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date),
                                            to: calendar.startOfDay(for: Date())).day ?? 0
        switch days {
        case 0: return date.formatted(date: .omitted, time: .shortened)
        case 1: return "Yesterday"
        case 2...7: return date.formatted(.dateTime.weekday(.wide))
        default: return date.ISO8601Format(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        }
    }

    private var detailLabel: String {
        if isVoice {
            let seconds = chat.recordingDurationSeconds ?? (chat.endedReason == nil && chat.vapiCallId == nil ? nil : chat.lastMessageAt.timeIntervalSince(chat.createdAt))
            guard let seconds, seconds > 0 else { return "Voice" }
            let total = Int(seconds.rounded())
            return "Voice · \(total / 60):\(String(format: "%02d", total % 60))"
        }
        guard let count else { return "Text" }
        return "Text · \(count) \(count == 1 ? "message" : "messages")"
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
