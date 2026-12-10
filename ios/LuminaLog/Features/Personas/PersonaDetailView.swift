import SwiftUI

struct PersonaDetailView: View {

    @ObservedObject private var listViewModel: PersonasViewModel
    @StateObject private var viewModel: PersonaDetailViewModel
    @State private var pendingKind: ChatKind?
    @State private var showAgeConfirmation = false
    @EnvironmentObject private var services: AppServices
    @State private var history: [Chat] = []
    @State private var historyLoaded = false
    private let onChat: (PersonaContext) -> Void
    private let onCall: (PersonaContext) -> Void

    init(
        persona: Persona,
        listViewModel: PersonasViewModel,
        onChat: @escaping (PersonaContext) -> Void,
        onCall: @escaping (PersonaContext) -> Void
    ) {
        self.listViewModel = listViewModel
        _viewModel = StateObject(wrappedValue: PersonaDetailViewModel(persona: persona))
        self.onChat = onChat
        self.onCall = onCall
    }

    /// Live copy so the star reflects optimistic updates from the list model.
    private var persona: Persona { listViewModel.persona(id: viewModel.persona.id) ?? viewModel.persona }

    var body: some View {
        ScrollView {
            VStack(spacing: Spacing.m) {
                if persona.gallery.count > 1 {
                    PersonaGalleryView(persona: persona)
                        .padding(.top, Spacing.s)
                } else {
                    PersonaAvatarView(persona: persona, size: 120)
                        .padding(.top, Spacing.m)
                }

                VStack(spacing: Spacing.xs) {
                    Text(persona.name)
                        .font(.journalDetailTitle)
                        .foregroundStyle(Color.textPrimary)
                        .multilineTextAlignment(.center)
                    Text(persona.category)
                        .font(.captionText.weight(.semibold))
                        .foregroundStyle(Color.accentText)
                        .textCase(.uppercase)
                        .kerning(1)
                }

                HStack(spacing: Spacing.m) {
                    if let rating = persona.averageRating {
                        Label(String(format: "%.1f", rating), systemImage: "star.fill")
                    } else {
                        Text("No ratings yet")
                    }
                    Label(persona.chatCount.map { "\($0) chats" } ?? "Chat count unavailable", systemImage: "bubble.left")
                }
                .font(.captionText)
                .foregroundStyle(Color.textSecondary)

                Text(viewModel.displayDescription)
                    .font(.journalBody)
                    .foregroundStyle(Color.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if let disclaimer = viewModel.disclaimer {
                    Label(disclaimer, systemImage: "info.circle")
                        .font(.captionText)
                        .foregroundStyle(Color.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Spacing.m)
                        .background(RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous).fill(Color.accentTint))
                }

                HStack(spacing: Spacing.s) {
                    Image(systemName: "waveform").foregroundStyle(Color.tintVoice)
                    Text("Voice: \(voiceLabel)")
                        .font(.uiBody)
                        .foregroundStyle(Color.textSecondary)
                    Spacer()
                }

                sharingSection

                HStack(spacing: Spacing.s) {
                    actionButton("Chat", systemImage: "bubble.left.fill", prominent: true) { start(.text) }
                    actionButton("Call", systemImage: "phone.fill", prominent: false) { start(.voice) }
                }
                .padding(.top, Spacing.s)

                conversationHistory
            }
            .padding(.horizontal, Spacing.screenMargin)
            .padding(.bottom, AppTabBar.scrollBottomPadding)
        }
        .background(Color.appBackground.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                PersonaStarButton(isFavorite: persona.isFavorite) {
                    Task { await listViewModel.toggleFavorite(persona) }
                }
            }
        }
        .task {
            var historyTask: Task<Void, Never>?
            defer { historyTask?.cancel() }
            for await uid in services.auth.authStateStream() {
                guard !Task.isCancelled else { return }
                historyTask?.cancel()
                history = []
                historyLoaded = false
                guard let uid else { historyLoaded = true; continue }
                historyTask = Task { @MainActor in
                    for await chats in services.chats.personaChats() {
                        guard !Task.isCancelled, services.auth.currentUserId == uid else { return }
                        history = PersonaDetailViewModel.history(chats, personaID: persona.id, userID: uid)
                        historyLoaded = true
                    }
                    if !Task.isCancelled, services.auth.currentUserId == uid { historyLoaded = true }
                }
            }
        }
        .alert("Confirm you are 18 or older", isPresented: $showAgeConfirmation) {
            Button("I am 18 or older") { confirmAge() }
            Button("Cancel", role: .cancel) { pendingKind = nil }
        } message: {
            Text("\(persona.name) is an AI companion for adults. You will only be asked once.")
        }
    }

    private var conversationHistory: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text("Past conversations")
                .font(.sectionHeader)
                .foregroundStyle(Color.textPrimary)
            if !historyLoaded {
                ProgressView().tint(Color.accentWarm)
            } else if history.isEmpty {
                Text("No chats or calls yet.")
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)
            } else {
                ForEach(history) { chat in
                    NavigationLink {
                        if chat.kind == .voice {
                            VoiceCallDetailView(chatId: chat.id, repository: services.chats,
                                                media: services.media, importer: services.voiceRecordingImporter)
                        } else {
                            ChatView(chatId: chat.id, kind: chat.kind, title: ChatListViewModel.displayTitle(for: chat),
                                     chats: services.chats, ai: services.ai, speech: services.speech)
                        }
                    } label: {
                        HStack(spacing: Spacing.s) {
                            Image(systemName: chat.kind == .voice ? "phone.fill" : "bubble.left.fill")
                                .foregroundStyle(Color.accentWarm)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(chat.kind == .voice ? "Call" : "Chat")
                                    .font(.uiBody.weight(.semibold))
                                    .foregroundStyle(Color.textPrimary)
                                Text(chat.lastMessageAt, format: .dateTime.year().month().day().hour().minute())
                                    .font(.captionText)
                                    .foregroundStyle(Color.textSecondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(Color.textTertiary)
                        }
                        .padding(Spacing.m)
                        .background(RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous).fill(Color.cardBackground))
                        .overlay(RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous).stroke(Color.line, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, Spacing.s)
    }

    private var voiceLabel: String {
        persona.voiceId.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ").capitalized
    }

    private var sharingSection: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text("Share with \(persona.name)")
                .font(.sectionHeader)
                .foregroundStyle(Color.textPrimary)
            Toggle("Memories", isOn: $viewModel.sharing.memories)
            Toggle("Journal entries", isOn: $viewModel.sharing.journalEntries)
            Toggle("Biography", isOn: $viewModel.sharing.biography)
        }
        .font(.uiBody)
        .tint(Color.accentWarm)
        .padding(Spacing.m)
        .background(RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous).fill(Color.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous).stroke(Color.line, lineWidth: 1))
    }

    private func actionButton(_ title: String, systemImage: String, prominent: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.uiBody.weight(.semibold))
                .foregroundStyle(prominent ? Color.onAccent : Color.accentText)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous).fill(prominent ? Color.accentWarm : Color.clear))
                .overlay(RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous).stroke(Color.accentWarm, lineWidth: prominent ? 0 : 1.5))
        }
    }

    private func start(_ kind: ChatKind) {
        viewModel.update(persona: persona)
        switch viewModel.decide() {
        case .needsAgeConfirmation:
            pendingKind = kind
            showAgeConfirmation = true
        case .proceed(let context):
            route(context, kind)
        }
    }

    private func confirmAge() {
        guard let kind = pendingKind else { return }
        pendingKind = nil
        if case .proceed(let context) = viewModel.confirmAge() { route(context, kind) }
    }

    private func route(_ context: PersonaContext, _ kind: ChatKind) {
        switch kind {
        case .text: onChat(context)
        case .voice: onCall(context)
        }
    }
}

#Preview("Detail - historical") {
    NavigationStack {
        PersonaDetailView(persona: PersonaFixtures.curie, listViewModel: PersonasViewModel(service: MockPersonaService()), onChat: { _ in }, onCall: { _ in })
    }
}

#Preview("Detail - companion") {
    NavigationStack {
        PersonaDetailView(persona: PersonaFixtures.companion, listViewModel: PersonasViewModel(service: MockPersonaService()), onChat: { _ in }, onCall: { _ in })
    }
}

/// Loads the current catalogue record when opening a persona from conversation history.
struct PersonaHistoryDetailView: View {
    let personaID: String
    @EnvironmentObject private var services: AppServices
    var body: some View {
        PersonaHistoryLoader(personaID: personaID, service: services.personaService)
    }
}

private struct PersonaHistoryLoader: View {
    let personaID: String
    @StateObject private var model: PersonasViewModel
    @State private var request: PersonaConversationRequest?

    init(personaID: String, service: PersonaService) {
        self.personaID = personaID
        _model = StateObject(wrappedValue: PersonasViewModel(service: service))
    }

    var body: some View {
        Group {
            if let persona = model.persona(id: personaID) {
                PersonaDetailView(persona: persona, listViewModel: model,
                    onChat: { request = PersonaConversationRequest(context: $0, kind: .text) },
                    onCall: { request = PersonaConversationRequest(context: $0, kind: .voice) })
            } else if model.isLoading {
                ProgressView("Loading persona")
            } else {
                VStack(spacing: Spacing.m) {
                    Text(model.errorMessage ?? "This persona is no longer available.")
                    Button("Try again") { Task { await model.load() } }
                }
            }
        }
        .task { await model.load() }
        .fullScreenCover(item: $request) { PersonaConversationCover(request: $0) }
    }
}

struct PersonaHistoryLink: View {
    let persona: ChatPersona
    var body: some View {
        NavigationLink { PersonaHistoryDetailView(personaID: persona.personaId) } label: {
            HStack(spacing: Spacing.s) {
                ChatPersonaAvatar(name: persona.name, avatarURL: persona.avatarURL, size: 36)
                Text(persona.name).font(.uiBody.weight(.medium))
                Spacer()
                Text("View persona").font(.captionText)
                Image(systemName: "chevron.right").font(.captionText)
            }
            .foregroundStyle(Color.textPrimary)
            .padding(.horizontal, Spacing.screenMargin)
            .frame(minHeight: 48)
        }
        .accessibilityLabel("View persona \(persona.name)")
    }
}
