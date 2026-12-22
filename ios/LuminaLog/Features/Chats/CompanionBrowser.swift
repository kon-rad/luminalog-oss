import SwiftUI

struct JournalCompanion: Decodable, Identifiable, Hashable {
    let id: String
    let name: String
    let tagline: String
    let description: String
    let openingLine: String
    let kind: String
    let tags: [String]
    let avatarURL: URL?
    let thumbnail: URL?
    let images: [URL]
    let ageGate: Bool?

    var gallery: [URL] {
        var seen = Set<URL>()
        return ([avatarURL].compactMap { $0 } + images).filter { seen.insert($0).inserted }
    }

    var group: String {
        switch kind {
        case "historical": return "Historical"
        case "public_domain": return "Literary"
        default: return "Fictional"
        }
    }

    var included: Bool {
        guard ageGate != true else { return false }
        switch kind {
        case "original": return !["coach-rhea", "atlas-career-mentor", "elder-anaya"].contains(id)
        case "historical", "public_domain": return true
        default: return false
        }
    }
}

struct CompanionDirectory: Hashable {}

// Keep the Menu navigation stack intact when returning from a chat or transcript.
struct MenuPersonas: View {
    @EnvironmentObject private var services: AppServices
    @EnvironmentObject private var chrome: AppChrome
    let api: ProxyAPIClient
    @Binding var path: NavigationPath
    @State private var caller: JournalCompanion?

    var body: some View {
        CompanionBrowser(api: api, chats: services.chats) { chat in
            path.append(ChatRoute(chat: chat, isNew: true))
        } call: { caller = $0 }
        .navigationDestination(for: ChatRoute.self) { route in
            Group {
                if route.kind == .voice {
                    VoiceCallDetailView(chatId: route.chatId, repository: services.chats, media: services.media)
                } else {
                    ChatView(chatId: route.chatId, kind: route.kind, title: route.title,
                             journalTitle: nil, isNew: route.isNew, chats: services.chats,
                             ai: services.ai, speech: services.speech)
                }
            }
            .onAppear { chrome.tabBarHidden = true }
            .onDisappear { chrome.tabBarHidden = false }
        }
        .fullScreenCover(item: $caller) { person in
            VoiceCallView(voice: services.voice, chats: services.chats, credits: services.credits,
                          companion: person, onViewTranscript: { chat in
                caller = nil
                path.append(ChatRoute(chat: chat))
            })
        }
    }
}

private struct EarlierCatalog: Decodable {
    let personas: [JournalCompanion]
}

struct CompanionBrowser: View {
    @EnvironmentObject private var services: AppServices
    let api: ProxyAPIClient
    let chats: ChatRepository
    let open: (Chat) -> Void
    let call: (JournalCompanion) -> Void
    @State private var people: [JournalCompanion]?
    @State private var query = ""
    @State private var filter = "All"
    @State private var requiresVault = false
    @State private var failed = false
    @State private var loading = false

    private var matches: [JournalCompanion] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return (people ?? []).filter { person in
            guard filter == "All" || filter == person.group ||
                    (filter == "With photos" && !person.gallery.isEmpty) else { return false }
            let fields = [person.name, person.tagline, person.description, person.group] + person.tags
            return term.isEmpty || fields.joined(separator: " ").localizedStandardContains(term)
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Spacing.m) {
                ThemedSearchField(placeholder: "Name, place or interest", text: $query)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Spacing.s) {
                        ForEach(["All", "With photos", "Fictional", "Historical", "Literary"], id: \.self) { option in
                            FilterChip(title: option, isSelected: filter == option) { filter = option }
                                .frame(minHeight: 44)
                        }
                    }
                }
                if failed {
                    Button(people == nil ? "Couldn’t load personas. Retry" : "Some personas couldn’t load. Retry") {
                        Task { await load() }
                    }
                }
                if requiresVault {
                    Text("A portable vault account is required to chat or call.")
                }
                if people != nil {
                    let rows = matches
                    Text("\(rows.count) personas").font(.captionText).foregroundStyle(Color.textSecondary)
                    if rows.isEmpty { Text("No matches. Try another search or filter.") }
                    ForEach(rows) { person in
                        NavigationLink(value: person) {
                            HStack(spacing: Spacing.m) {
                                PersonaPhoto(person: person, url: person.thumbnail ?? person.gallery.first)
                                    .frame(width: 64, height: 76)
                                    .clipShape(RoundedRectangle(cornerRadius: CornerRadius.large))
                                VStack(alignment: .leading, spacing: Spacing.xs) {
                                    Text(person.name).font(.uiBody.bold()).foregroundStyle(Color.textPrimary)
                                    Text(person.tagline).font(.captionText).foregroundStyle(Color.textSecondary)
                                    Text(person.group).font(.captionText).foregroundStyle(Color.accentWarm)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(Color.textSecondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Divider()
                    }
                } else if loading { ProgressView() }
            }
            .padding(.horizontal, Spacing.screenMargin)
            .padding(.bottom, AppTabBar.scrollBottomPadding)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Color.appBackground)
        .navigationTitle("Personas")
        .navigationDestination(for: JournalCompanion.self) { person in
            PersonaProfile(person: person, chats: chats, requiresVault: requiresVault, open: open, call: call)
        }
        .task { if people == nil { await load() } }
        .refreshable { await load() }
    }

    private func load() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        requiresVault = (try? await services.vaultRouter?.vault()) == nil
        async let current: [JournalCompanion]? = try? api.get(path: "/v1/personas/companions")
        async let earlier: EarlierCatalog? = try? api.get(path: "/v1/personas")
        let (pilot, archive) = await (current, earlier)
        guard !Task.isCancelled else { return }
        failed = pilot == nil || archive == nil
        guard pilot != nil || archive != nil else { return }
        var seen = Set<String>()
        let catalog = (archive?.personas ?? []) + (pilot ?? [])
        let unique = catalog.filter { $0.included && seen.insert($0.id).inserted }
        people = unique.sorted {
            if $0.gallery.isEmpty != $1.gallery.isEmpty { return !$0.gallery.isEmpty }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}

private struct PersonaPhoto: View {
    let person: JournalCompanion
    let url: URL?

    var body: some View {
        Color.accentWarm.opacity(0.12)
            .overlay {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else if url != nil && phase.error == nil {
                        ProgressView()
                    } else {
                        Text(person.name.split(separator: " ").prefix(2).map { String($0.prefix(1)) }.joined())
                            .font(.title2.bold()).foregroundStyle(Color.accentWarm)
                    }
                }
            }
            .clipped()
            .accessibilityHidden(true)
    }
}

private struct PersonaProfile: View {
    let person: JournalCompanion
    let chats: ChatRepository
    let requiresVault: Bool
    let open: (Chat) -> Void
    let call: (JournalCompanion) -> Void
    @State private var page = 0
    @State private var starting = false
    @State private var chatFailed = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.m) {
                if !person.gallery.isEmpty { gallery }
                Text(person.name).font(.journalTitle)
                Text(person.tagline).font(.uiBody).foregroundStyle(Color.textSecondary)
                Text(person.group == "Historical" ? "AI portrayal of a historical figure" : "Fictional AI companion")
                    .font(.captionText).foregroundStyle(Color.accentWarm)
                if requiresVault {
                    Text("A portable vault account is required to chat or call.")
                } else {
                    HStack(spacing: Spacing.m) {
                        Button(action: startChat) {
                            Label("Chat", systemImage: "message.fill").frame(maxWidth: .infinity, minHeight: 44)
                        }.buttonStyle(.borderedProminent)
                        Button { call(person) } label: {
                            Label("Call", systemImage: "phone.fill").frame(maxWidth: .infinity, minHeight: 44)
                        }.buttonStyle(.bordered)
                    }
                    .tint(Color.accentWarm)
                    .disabled(starting)
                }
                Text(person.description).font(.uiBody)
                Text("“\(person.openingLine)”").italic()
                    .padding(Spacing.m).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: CornerRadius.large))
                Text(person.tags.joined(separator: " · ")).foregroundStyle(Color.textSecondary)
                Text("Only this conversation is shared with the AI. Your journal, biography and memories stay separate.")
                    .font(.captionText).foregroundStyle(Color.textSecondary)
            }
            .padding(.horizontal, Spacing.screenMargin)
            .padding(.bottom, AppTabBar.scrollBottomPadding)
        }
        .background(Color.appBackground)
        .navigationTitle(person.name)
        .navigationBarTitleDisplayMode(.inline)
        .alert("Couldn’t start this chat. Unlock your vault and try again.", isPresented: $chatFailed) {
            Button("OK") {}
        }
    }

    private var gallery: some View {
        let photos = person.gallery
        return Color.clear.aspectRatio(0.85, contentMode: .fit)
            .overlay {
                TabView(selection: $page) {
                    ForEach(photos.indices, id: \.self) { index in
                        PersonaPhoto(person: person, url: photos[index]).tag(index)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
            }
            .overlay(alignment: .top) {
                HStack(spacing: 4) {
                    ForEach(photos.indices, id: \.self) { index in
                        Capsule().fill(.white.opacity(index == page ? 1 : 0.4)).frame(height: 4)
                    }
                }
                .padding(12).shadow(radius: 2).allowsHitTesting(false)
            }
            .overlay(alignment: .bottomTrailing) {
                Text("\(page + 1) / \(photos.count)").font(.caption.bold())
                    .foregroundStyle(.white).padding(8).background(.black.opacity(0.55), in: Capsule())
                    .padding(12).allowsHitTesting(false)
            }
            .clipShape(RoundedRectangle(cornerRadius: CornerRadius.large))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(person.name) photos")
            .accessibilityValue("\(page + 1) of \(photos.count)")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: page = min(page + 1, photos.count - 1)
                case .decrement: page = max(page - 1, 0)
                @unknown default: break
                }
            }
    }

    private func startChat() {
        guard !starting else { return }
        starting = true
        Task {
            defer { starting = false }
            do {
                let chat = try await chats.createCompanionChat(kind: .text, name: person.name, personaId: person.id)
                open(chat)
            } catch { chatFailed = true }
        }
    }
}
