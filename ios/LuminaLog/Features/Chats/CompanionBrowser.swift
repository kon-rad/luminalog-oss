import SwiftUI

struct PersonaCredit: Decodable, Hashable {
    let title: String
    let author: String
    let source: URL
    let license: String
    let licenseURL: URL?
}

struct JournalCompanion: Decodable, Identifiable, Hashable {
    static let argo = JournalCompanion(
        id: "argo-companion", name: "Argo AI Companion", tagline: "Your journal companion",
        description: "Reflect on your entries with Argo using your preferred voice.",
        openingLine: "What would you like to explore?", kind: "original", tags: ["Journal"],
        avatarURL: nil, thumbnail: nil, images: []
    )
    var isArgo: Bool { id == Self.argo.id }

    static let aiCloneId = "ai-clone"

    let id: String
    let name: String
    let tagline: String
    var description: String
    let backstory: [String]?
    let openingLine: String
    let kind: String
    var tags: [String]
    let avatarURL: URL?
    let thumbnail: URL?
    let credits: [PersonaCredit]?
    private let storedImages: [URL]?
    let ageGate: Bool?
    let gender: String?
    let voiceId: String?
    let voiceProvider: String?
    // Session choices belong to this profile visit, never to catalog data.
    var sharing = true
    var saveHistory = true
    enum CodingKeys: String, CodingKey {
        case id, name, tagline, description, backstory, openingLine, kind, tags, avatarURL, thumbnail, credits, ageGate, gender, voiceId, voiceProvider
        case storedImages = "images"
    }

    init(
        id: String,
        name: String,
        tagline: String,
        description: String,
        backstory: [String]? = nil,
        openingLine: String,
        kind: String,
        tags: [String],
        avatarURL: URL?,
        thumbnail: URL?,
        images: [URL],
        credits: [PersonaCredit]? = nil,
        ageGate: Bool? = false,
        gender: String? = nil,
        voiceId: String? = nil,
        voiceProvider: String? = nil,
        sharing: Bool = true,
        saveHistory: Bool = true
    ) {
        self.id = id
        self.name = name
        self.tagline = tagline
        self.description = description
        self.backstory = backstory
        self.openingLine = openingLine
        self.kind = kind
        self.tags = tags
        self.avatarURL = avatarURL
        self.thumbnail = thumbnail
        self.storedImages = images
        self.credits = credits
        self.ageGate = ageGate
        self.gender = gender
        self.voiceId = voiceId
        self.voiceProvider = voiceProvider
        self.sharing = sharing
        self.saveHistory = saveHistory
    }

    var isUserClone: Bool { id == Self.aiCloneId }

    // Older catalog responses contain an import label in prose and tags.
    // Keep the original document key for saved chats and favorites.
    private var imported: Bool { id.hasPrefix("wengf-") }
    var portraitAsset: String { Self.assetName(for: id) }
    static func assetName(for id: String) -> String {
        "Persona-" + (id.hasPrefix("wengf-") ? "imported-" + id.dropFirst(6) : id)
    }

    var displayCard: Self {
        guard imported else { return self }
        var card = self
        card.tags.removeAll { $0.lowercased() == "wengf" }
        card.description = description.replacingOccurrences(
            of: " A fictional AI companion character from the WenGF app.", with: "", options: .caseInsensitive)
        return card
    }

    var gallery: [URL] {
        var seen = Set<URL>()
        let photos = ([avatarURL].compactMap { $0 } + (storedImages ?? [])).filter { seen.insert($0).inserted }
        guard !photos.isEmpty else { return [thumbnail].compactMap { $0 } }
        switch kind {
        case "original", "historical", "public_domain": return Array(photos.prefix(5))
        default: return photos
        }
    }

    var group: String {
        if isArgo { return "Argo" }
        if isUserClone { return "Your Clone" }
        switch kind {
        case "historical": return "Historical"
        case "living", "public_figure": return "Public figures"
        case "public_domain": return "Literary"
        default: return "Fictional"
        }
    }

    var included: Bool {
        if isUserClone { return true }
        guard ageGate != true else { return false }
        switch kind {
        case "original", "historical", "public_domain", "public_figure", "living": return true
        default: return false
        }
    }

    /// Predefined, locked voice for this persona. Only Argo (regular journal calls,
    /// where `companion == nil`) allows choosing a voice.
    @MainActor
    var resolvedCallVoice: CallVoiceChoice {
        if isArgo { return CallVoicePreference.shared.selected }
        if isUserClone {
            return PersonalCallVoice.exists ? .personal : defaultGenderVoice
        }
        if let voiceId, let choice = CallVoiceChoice.resolve(voiceId),
           choice != .device, choice != .personal {
            // Older directory responses may pair a supported speaker with the wrong profile.
            switch gender?.lowercased() {
            case "male" where !choice.isMaleKokoro, "female" where choice.isMaleKokoro:
                return defaultGenderVoice
            default:
                return choice
            }
        }
        return defaultGenderVoice
    }

    private var defaultGenderVoice: CallVoiceChoice {
        switch gender?.lowercased() {
        case "male": return .adam
        case "female": return .bella
        default: return .heart
        }
    }

    static func aiClone(profile: UserProfile?, avatarURL: URL?, portraitSummary: String?) -> JournalCompanion {
        let trimmedName = profile?.displayName.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = trimmedName.isEmpty ? "My AI Clone" : "\(trimmedName) (AI Clone)"
        let bio = profile?.biography.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let description: String
        if !bio.isEmpty {
            description = bio
        } else if let portraitSummary, !portraitSummary.isEmpty {
            description = portraitSummary
        } else {
            description = "An AI mirror built directly from your user profile, About me memories and your cloned voice. Fill out your profile and clone your voice below to talk with yourself."
        }
        let greeting = trimmedName.isEmpty
            ? "Hey — it's me, your AI clone. What are we thinking through today?"
            : "Hey \(trimmedName) — it's your AI clone. What are we thinking through today?"
        return JournalCompanion(
            id: aiCloneId,
            name: title,
            tagline: "Your AI clone · Your profile and voice",
            description: description,
            openingLine: greeting,
            kind: "clone",
            tags: ["ai clone", "my voice", "my profile", "self-reflection"],
            avatarURL: avatarURL,
            thumbnail: avatarURL,
            images: avatarURL.map { [$0] } ?? [],
            ageGate: false,
            gender: profile?.details.gender,
            voiceId: CallVoiceChoice.personal.rawValue,
            voiceProvider: "pocket-tts"
        )
    }
}

extension ChatRepository {
    func startConversation(kind: ChatKind, companion: JournalCompanion?,
                           journalId: String?, journalTitle: String?, mirrorId: String? = nil) async throws -> Chat {
        if let companion, !companion.isArgo {
            return try await createCompanionChat(
                kind: kind, name: companion.name, personaId: companion.id,
                sharing: companion.sharing, save: companion.saveHistory,
                journalId: journalId, journalTitle: journalTitle
            )
        }
        return try await createChat(kind: kind, title: kind == .voice ? "Voice call" : "New chat",
                                    journalId: journalId, journalTitle: journalTitle, mirrorId: mirrorId)
    }
}

// Keep the calling navigation stack intact when returning from a chat or transcript.
struct MenuPersonas: View {
    @EnvironmentObject private var services: AppServices
    @EnvironmentObject private var chrome: AppChrome
    let api: ProxyAPIClient
    @Binding var path: NavigationPath
    var journal: JournalChatRequest? = nil
    @State private var caller: JournalCompanion?

    var body: some View {
        if let owner = services.auth.currentUserId {
            browser(owner: owner).id(owner)
        }
    }

    private func browser(owner: String) -> some View {
        CompanionBrowser(owner: owner, api: api, chats: services.chats, journal: journal) { caller = $0 }
        .navigationDestination(for: ChatRoute.self) { route in
            Group {
                if route.kind == .voice {
                    VoiceCallDetailView(chatId: route.chatId, repository: services.chats, media: services.media)
                } else {
                    ChatView(chatId: route.chatId, kind: route.kind, title: route.title,
                             journalTitle: route.journalTitle, isNew: route.isNew, chats: services.chats,
                             ai: services.ai, speech: services.speech)
                }
            }
            .onAppear { chrome.tabBarHidden = true }
            .onDisappear { chrome.tabBarHidden = false }
        }
        .fullScreenCover(item: $caller) { person in
            VoiceCallView(voice: services.voice, chats: services.chats, credits: services.credits,
                          journalId: person.sharing ? journal?.journalId : nil,
                          journalTitle: person.sharing ? journal?.journalTitle : nil,
                          companion: person.isArgo ? nil : person, onViewTranscript: { chat in
                caller = nil
                path.append(ChatRoute(chat: chat))
            })
        }
    }
}

private struct PersonaStarButton: View {
    let person: JournalCompanion
    @Binding var favorites: Set<String>

    private var isFavorite: Bool { favorites.contains(person.id) }

    private func toggle() {
        if isFavorite { favorites.remove(person.id) }
        else { favorites.insert(person.id) }
    }

    var body: some View {
        Button(action: toggle) {
            Image(systemName: isFavorite ? "star.fill" : "star")
                .font(.system(size: 20))
                .foregroundStyle(isFavorite ? Color.accentWarm : Color.textSecondary)
                .frame(width: 44, height: 44)
        }
        .argoPlainButton()
        .accessibilityValue(person.name)
        .accessibilityLabel(isFavorite ? "Remove from favorites" : "Add to favorites")
    }
}

struct CompanionBrowser: View {
    @EnvironmentObject private var services: AppServices
    let api: ProxyAPIClient
    let chats: ChatRepository
    let call: (JournalCompanion) -> Void
    let journal: JournalChatRequest?
    @AppStorage private var favoriteData: Data
    private var favorites: Set<String> {
        get { (try? JSONDecoder().decode(Set<String>.self, from: favoriteData)) ?? [] }
        nonmutating set {
            if let data = try? JSONEncoder().encode(newValue) { favoriteData = data }
        }
    }

    init(owner: String, api: ProxyAPIClient, chats: ChatRepository,
         journal: JournalChatRequest? = nil, call: @escaping (JournalCompanion) -> Void) {
        _favoriteData = AppStorage(wrappedValue: Data(), "personaFavorites.v1." + owner)
        self.api = api
        self.chats = chats
        self.call = call
        self.journal = journal
        if journal != nil { _filter = State(initialValue: "All") }
    }

    private var favoriteBinding: Binding<Set<String>> {
        Binding(get: { favorites }, set: { favorites = $0 })
    }

    @State private var people: [JournalCompanion]?
    @State private var userClone = JournalCompanion.aiClone(profile: nil, avatarURL: nil, portraitSummary: nil)
    @State private var cloneLoaded = false
    @State private var query = ""
    @State private var filter = "Favorites"
    @State private var failed = false
    @State private var loading = false

    @State private var sort = "A–Z"
    @State private var more = false
    @State private var total = 0
    @State private var requestID = UUID()

    private struct Selection: Equatable, Encodable {
        let query, filter, sort: String
        let favorites: [String]
    }
    private struct Page: Decodable {
        let people: [JournalCompanion]
        let more: Bool
        let total: Int
    }
    private var selection: Selection {
        Selection(query: query, filter: filter, sort: sort,
                  favorites: filter == "Favorites" ? favorites.sorted() : [])
    }

    private func matches(_ person: JournalCompanion) -> Bool {
        let filterAllows = filter == "All" || (filter == "Favorites" && favorites.contains(person.id))
        guard filterAllows else { return false }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return true }
        let fields = [person.name, person.tagline, person.description, person.group] + person.tags
        return fields.joined(separator: " ").localizedStandardContains(term)
    }

    private var displayedRows: [JournalCompanion] {
        var list = people ?? []
        if matches(userClone) {
            list.insert(userClone, at: 0)
        }
        if matches(.argo) { list.insert(.argo, at: 0) }
        return list
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Spacing.m) {
                ThemedSearchField(placeholder: "Name, place or interest", text: $query)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Spacing.s) {
                        ForEach(["Favorites", "All", "Fictional", "Historical", "Public figures", "Literary"], id: \.self) { option in
                            FilterChip(title: option, tint: filter == option ? .accentWarm : .accentText, isSelected: filter == option) { filter = option }
                                .frame(minHeight: 44)
                        }
                    }
                }
                HStack(spacing: Spacing.s) {
                    Text("Sort by").font(.captionText)
                    ForEach(["A–Z", "Most popular"], id: \.self) { option in
                        FilterChip(title: option, tint: .accentWarm, isSelected: sort == option) { sort = option }
                            .frame(minHeight: 44)
                    }
                }
                if people != nil || matches(userClone) || matches(.argo) {
                    let rows = displayedRows
                    if people != nil {
                        let displayedTotal = total + rows.count - (people?.count ?? 0)
                        Text("\(rows.count) of \(max(displayedTotal, rows.count)) personas")
                            .font(.captionText).foregroundStyle(Color.textSecondary)
                    }
                    if rows.isEmpty {
                        Text(filter == "Favorites" && query.isEmpty
                             ? "Tap the star on a persona to keep it here on this device."
                             : "No matches. Try another search or filter.")
                    }
                    ForEach(rows) { person in
                        HStack(spacing: Spacing.s) {
                            NavigationLink(value: person) {
                                HStack(spacing: Spacing.m) {
                                    PersonaPhoto(person: person, fullSize: nil)
                                        .frame(width: 64, height: 76)
                                        .clipShape(RoundedRectangle(cornerRadius: CornerRadius.large))
                                    VStack(alignment: .leading, spacing: Spacing.xs) {
                                        Text(person.name).font(.uiBody.bold()).foregroundStyle(Color.textPrimary)
                                        Text(person.tagline).font(.captionText).foregroundStyle(Color.textSecondary)
                                        Text("\(person.group) · Chat or call").font(.captionText).foregroundStyle(Color.accentText)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right").foregroundStyle(Color.textSecondary)
                                }
                                .contentShape(Rectangle())
                            }
                            .argoPlainButton()
                            PersonaStarButton(person: person, favorites: favoriteBinding)
                        }
                        Divider().overlay(Color.line)
                    }
                }
                if failed {
                    Button("Couldn’t load personas. Retry") { Task { await load(reset: people == nil) } }
                } else if loading {
                    if people != nil { ProgressView().frame(maxWidth: .infinity) }
                } else if more {
                    Button("Load more personas") { Task { await load(reset: false) } }
                        .onAppear { Task { await load(reset: false) } }
                }
            }
            .padding(.horizontal, Spacing.screenMargin)
            .padding(.bottom, AppTabBar.scrollBottomPadding)
        }
        .overlay {
            if loading && people == nil { ProgressView().allowsHitTesting(false) }
        }
        #if !os(visionOS)
        .scrollDismissesKeyboard(.interactively)
        #endif
        .foregroundStyle(Color.textPrimary)
        .tint(Color.accentWarm)
        .background(Color.appBackground)
        .navigationTitle(journal.map { $0.kind == .voice ? "Call with" : "Chat with" } ?? "Personas")
        .navigationDestination(for: JournalCompanion.self) { person in
            PersonaProfile(person: person.isUserClone ? userClone : person, favorites: favoriteBinding, chats: chats, call: call, journal: journal)
        }
        .task {
            if !cloneLoaded { await loadUserClone() }
        }
        .task(id: selection) {
            if people != nil && selection == loadedSelection { return }
            await load(reset: true)
        }
        .refreshable {
            await loadUserClone()
            await load(reset: true)
        }
    }

    private func loadUserClone() async {
        var loadedProfile: UserProfile?
        for await value in services.profiles.profile() {
            loadedProfile = value
            break
        }
        guard !Task.isCancelled else { return }
        userClone = .aiClone(profile: loadedProfile, avatarURL: userClone.avatarURL, portraitSummary: nil)
        var resolvedAvatar: URL?
        if let rawURL = loadedProfile?.photoURL {
            if rawURL.scheme == "http" || rawURL.scheme == "https" {
                resolvedAvatar = rawURL
            } else {
                resolvedAvatar = try? await services.media.localFileURL(for: rawURL.absoluteString)
            }
        }
        guard !Task.isCancelled else { return }
        userClone = .aiClone(profile: loadedProfile, avatarURL: resolvedAvatar, portraitSummary: nil)
        let facts = (try? await services.userFacts.all()) ?? []
        let portraitLines = UserFactsMemory.portrait(facts, now: Date()).prefix(4).map(\.statement)
        let summary = portraitLines.isEmpty ? nil : portraitLines.joined(separator: " ")
        guard !Task.isCancelled else { return }
        userClone = JournalCompanion.aiClone(profile: loadedProfile, avatarURL: resolvedAvatar, portraitSummary: summary)
        cloneLoaded = true
    }

    @State private var loadedSelection: Selection?

    private func load(reset: Bool) async {
        let current = selection
        guard reset || (!loading && more && current == loadedSelection) else { return }
        let token = UUID()
        requestID = token
        loading = true
        failed = false
        if reset { people = nil; more = false }
        defer { if requestID == token { loading = false } }
        do {
            if reset && !current.query.isEmpty { try await Task.sleep(for: .milliseconds(250)) }
            let previous = people ?? []
            struct Request: Encodable {
                let query, filter, sort: String
                let favorites, seen: [String]
            }
            let request = Request(query: current.query, filter: current.filter, sort: current.sort,
                                  favorites: current.favorites, seen: previous.map(\.id))
            let page: Page = try await api.post(path: "/v1/personas/directory", body: request)
            guard token == requestID, current == selection, !Task.isCancelled else { return }
            people = previous + page.people.filter { $0.included && !$0.isUserClone && !$0.isArgo }.map(\.displayCard)
            total = page.total
            more = page.more
            loadedSelection = current
        } catch {
            if token == requestID && !Task.isCancelled { failed = true }
        }
    }
}

struct PersonaPhoto: View {
    let person: JournalCompanion
    // A nil fullSize is a directory cell. Only the first slide uses the avatar.
    let fullSize: URL?
    var contentMode: ContentMode = .fill
    var mouthLevel: CGFloat? = nil
    @State private var loaded: UIImage?
    @State private var finished = false

    var body: some View {
        let avatar = fullSize == nil || fullSize == person.gallery.first
        let preview = (avatar && !person.isUserClone) ? UIImage(named: person.portraitAsset) : nil
        Color.accentTint
            .overlay {
                if let image = loaded ?? preview {
                    if let mouthLevel {
                        CallPortrait(image: image, level: mouthLevel)
                    } else {
                        Image(uiImage: image).resizable().aspectRatio(contentMode: contentMode)
                    }
                } else {
                    if !finished {
                        ProgressView()
                    } else if fullSize != nil && !avatar {
                        Image(systemName: "photo").foregroundStyle(Color.textSecondary)
                    } else {
                        Text(initials)
                            .font(.sectionHeader).foregroundStyle(Color.accentText)
                    }
                }
            }
            .clipped()
            .accessibilityHidden(true)
            .task(id: self.request) {
                finished = false
                defer { if !Task.isCancelled { finished = true } }
                loaded = nil
                if let localURL = (fullSize ?? person.avatarURL ?? person.thumbnail), localURL.isFileURL {
                    loaded = UIImage(contentsOfFile: localURL.path)
                    return
                }
                if avatar, let thumb = await CardImageLoader.load(person.thumbnail) {
                    guard !Task.isCancelled else { return }
                    loaded = thumb
                }
                let original = fullSize ?? (loaded == nil && preview == nil ? person.gallery.first : nil)
                if let original, let image = await CardImageLoader.load(original), !Task.isCancelled {
                    loaded = image
                }
            }
    }

    private var initials: String {
        let clean = person.name.replacingOccurrences(of: " (AI Clone)", with: "")
        return clean.split(separator: " ").prefix(2).map { String($0.prefix(1)) }.joined()
    }

    private var request: [URL?] { [fullSize, person.avatarURL, person.thumbnail, person.gallery.first] }
}

private struct PersonaProfile: View {
    let person: JournalCompanion
    @Binding var favorites: Set<String>
    let chats: ChatRepository
    @EnvironmentObject private var services: AppServices
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var sharing = true
    @State private var saveHistory = true
    @State private var temporaryChat: Chat?
    @State private var history: [Chat]?
    @State private var savedChat: ChatRoute?
    @EnvironmentObject private var chrome: AppChrome
    let call: (JournalCompanion) -> Void
    var journal: JournalChatRequest? = nil
    @State private var page = 0
    @State private var enlarged = false
    @State private var starting = false
    @State private var chatFailed = false
    @State private var hasClonedVoice = PersonalCallVoice.exists
    @State private var enrollingVoice = false
    @State private var removingVoice = false
    @State private var previewingVoice = false
    @State private var voicePreviewError: String?
    @State private var voicePreviewTask: Task<Void, Never>?
    @State private var previewPlayer = CallVoicePreviewPlayer()
    @State private var promptVoiceBeforeCall = false

    private var neuralAvailable: Bool {
        ProcessInfo.processInfo.physicalMemory >= LocalVoiceEngines.neuralVoiceMinimumMemory
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.m) {
                if !person.gallery.isEmpty {
                    gallery
                        .frame(maxWidth: 500)
                        .frame(maxWidth: .infinity)
                    if let credits = person.credits, credits.indices.contains(page) {
                        let credit = credits[page]
                        HStack(spacing: Spacing.xs) {
                            Link(credit.author, destination: credit.source)
                            Text("·")
                            if let licenseURL = credit.licenseURL {
                                Link(credit.license, destination: licenseURL)
                            } else {
                                Text(credit.license)
                            }
                            Text("· Resized")
                        }
                        .font(.captionText)
                        .foregroundStyle(Color.textSecondary)
                        .tint(Color.accentText)
                    } else if let photoCredit {
                        Text(photoCredit).font(.captionText).tint(Color.accentText)
                    }
                } else if person.isUserClone {
                    PersonaPhoto(person: person, fullSize: nil)
                        .frame(width: 112, height: 112)
                        .clipShape(Circle())
                        .frame(maxWidth: .infinity)
                        .padding(.top, Spacing.s)
                }
                if !person.isUserClone {
                    Text(person.tagline).font(.uiBody).foregroundStyle(Color.textSecondary)
                    Text(roleLabel).font(.captionText).foregroundStyle(Color.accentText)
                    Text(person.description).font(.journalBody)
                }
                if let paragraphs = person.backstory, !paragraphs.isEmpty {
                    DisclosureGroup("Backstory") {
                        VStack(alignment: .leading, spacing: Spacing.m) {
                            ForEach(paragraphs, id: \.self) { Text($0).font(.journalBody) }
                        }.padding(.top, Spacing.s)
                    }
                    .font(.uiBody.bold())
                }
                if let journal, sharing {
                    Label(journal.journalTitle, systemImage: "book.closed")
                        .font(.uiBody).foregroundStyle(Color.accentText)
                }
                Group {
                    if typeSize.isAccessibilitySize {
                        VStack(spacing: Spacing.s) { actions }
                    } else {
                        HStack(spacing: Spacing.s) { actions }
                    }
                }
                .font(.uiBody.weight(.semibold))
                .disabled(starting)
                if person.isUserClone {
                    cloneVoiceCard
                } else {
                    predefinedVoiceCard
                }
                if !person.isArgo {
                    VStack(alignment: .leading, spacing: Spacing.s) {
                        Toggle("Share my journal context", isOn: $sharing)
                            .font(.uiBody.bold()).foregroundStyle(Color.textPrimary).frame(minHeight: 44)
                        Text(sharing
                             ? (person.isUserClone
                                ? "Your profile defines your AI clone. Also share your recent journal entries and memories."
                                : "Allow access to your profile, memories and relevant journal entries.")
                             : (person.isUserClone
                                ? "Your profile still defines your AI clone, without sharing recent journal entries."
                                : "Only messages in this conversation go to the companion. You’re still signed in."))
                        Divider().overlay(Color.line)
                        Toggle("Save this conversation", isOn: $saveHistory)
                            .font(.uiBody.bold()).foregroundStyle(Color.textPrimary).frame(minHeight: 44)
                        Text(saveHistory ? "Keep chat history and call recordings. Your words can update your memories."
                                         : "Temporary. No saved chat, recording or new memories. Closing discards the conversation.")
                    }
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)
                    .tint(Color.accentWarm)
                    .padding(Spacing.m)
                    .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: CornerRadius.large))
                    .disabled(starting)
                }
                if person.isUserClone {
                    CloneAboutMe()
                } else {
                    Text("“\(person.openingLine)”").font(.promptQuote)
                        .padding(Spacing.m).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: CornerRadius.large))
                    Text(person.tags.joined(separator: " · ")).font(.captionText).foregroundStyle(Color.textSecondary)
                }
                Text("Past conversations").font(.sectionHeader)
                if let history {
                    if history.isEmpty {
                        Text("No saved conversations yet.").foregroundStyle(Color.textSecondary)
                    }
                    LazyVStack(spacing: Spacing.m) {
                        ForEach(history) { chat in
                            NavigationLink(value: ChatRoute(chat: chat)) {
                                ChatRow(chat: chat, repository: chats, person: person)
                            }.argoPlainButton()
                        }
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, Spacing.screenMargin)
            .padding(.bottom, AppTabBar.scrollBottomPadding)
        }
        .foregroundStyle(Color.textPrimary)
        .tint(Color.accentWarm)
        .background(Color.appBackground)
        .navigationTitle(person.name)
        .task(id: person.id) {
            for await items in chats.chats() {
                guard !Task.isCancelled else { return }
                history = items.filter { !$0.isTemporary && ($0.personaId == (person.isArgo ? nil : person.id)) && (journal == nil || $0.journalId == journal?.journalId) }
                    .sorted { $0.lastMessageAt > $1.lastMessageAt }
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                PersonaStarButton(person: person, favorites: $favorites)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .task {
            hasClonedVoice = PersonalCallVoice.exists
            // Pre-warm this persona's fixed voice in the background so calling feels instant.
            let targetVoice = person.resolvedCallVoice
            if targetVoice.isNeural && neuralAvailable {
                if targetVoice != .personal || PersonalCallVoice.exists {
                    try? await LocalVoiceEngines.shared.prepareVoice(targetVoice)
                }
            }
        }
        .onDisappear {
            voicePreviewTask?.cancel()
            previewPlayer.stop()
        }
        .fullScreenCover(isPresented: $enlarged) {
            NavigationStack {
                slides(contentMode: .fit)
                    .toolbarBackground(.hidden, for: .navigationBar)
                    .background(Color.appBackground)
                    .navigationTitle(person.name)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { enlarged = false }
                        }
                    }
            }
            .tint(Color.accentText)
        }
        .sheet(isPresented: $enrollingVoice) {
            PersonalVoiceEnrollment(saveButtonTitle: "Save Your Cloned Voice") {
                hasClonedVoice = PersonalCallVoice.exists
            }
        }
        .confirmationDialog("Clone your voice for your AI clone?", isPresented: $promptVoiceBeforeCall, titleVisibility: .visible) {
            if neuralAvailable {
                Button("Clone Your Voice") { enrollingVoice = true }
            }
            Button("Continue with default voice") { startCallNow() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Record a 10-second sample on this iPhone so your AI clone speaks in your own voice.")
        }
        .confirmationDialog("Delete your cloned voice from this iPhone?", isPresented: $removingVoice) {
            Button("Delete Cloned Voice", role: .destructive) {
                guard let owner = PersonalCallVoice.owner else { return }
                do {
                    try PersonalCallVoice.delete(for: owner)
                    hasClonedVoice = false
                    CallVoicePreference.shared.personalVoiceDeleted()
                    Task { await PocketCallSpeaker.shared.unload() }
                } catch {
                    voicePreviewError = "Couldn’t delete your cloned voice. Try again."
                }
            }
        } message: {
            Text("Existing call recordings will remain in your journal.")
        }
        .navigationDestination(item: $savedChat) { route in
            ChatView(chatId: route.chatId, kind: route.kind, title: route.title, journalTitle: route.journalTitle, isNew: true,
                     chats: chats, ai: services.ai, speech: services.speech)
                .onAppear { chrome.tabBarHidden = true }
                .onDisappear { chrome.tabBarHidden = false }
        }
        .fullScreenCover(item: $temporaryChat) { chat in
            NavigationStack {
                ChatView(chatId: chat.id, kind: .text, title: chat.title, journalTitle: chat.journalTitle, isNew: true,
                         chats: chats, ai: services.ai, speech: services.speech, temporaryChat: chat)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { temporaryChat = nil }
                        }
                    }
            }
        }
        .alert("Couldn’t start this chat. Check your connection and try again.", isPresented: $chatFailed) {
            Button("OK") {}
        }
    }

    private var roleLabel: String {
        if person.isArgo { return "Journal companion" }
        switch person.group {
        case "Historical": return "AI portrayal of a historical figure"
        case "Public figures": return "Public figure portrayal"
        default: return "Fictional AI companion"
        }
    }

    private var predefinedVoiceCard: some View {
        HStack(spacing: Spacing.s) {
            Image(systemName: "waveform")
                .foregroundStyle(Color.accentText)
            VStack(alignment: .leading, spacing: 2) {
                Text("Voice: \(person.resolvedCallVoice.title)")
                    .font(.uiBody.bold())
                    .foregroundStyle(Color.textPrimary)
                Text(person.isArgo ? "You can change this voice during a call." : "Predefined voice for this persona.")
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)
            }
            Spacer()
        }
        .padding(Spacing.m)
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: CornerRadius.large))
    }

    private var cloneVoiceCard: some View {
        VStack(spacing: Spacing.s) {
            HStack(spacing: Spacing.s) {
                Image(systemName: hasClonedVoice ? "checkmark.circle.fill" : "waveform.badge.mic")
                    .foregroundStyle(hasClonedVoice ? Color.accentWarm : Color.accentText)
                Text("Your Cloned Voice")
                    .font(.uiBody.bold())
                    .foregroundStyle(Color.textPrimary)
            }
            Text(hasClonedVoice
                 ? "Your encrypted on-device voice profile is ready and will be used automatically when calling your AI clone."
                 : "Record a 10-second sample on this iPhone to clone your voice privately with Pocket TTS. Your AI clone will speak with your voice on calls.")
                .font(.captionText)
                .foregroundStyle(Color.textSecondary)
            if !neuralAvailable {
                Text("This iPhone has limited memory for local voice cloning.")
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)
            } else if hasClonedVoice {
                HStack(spacing: Spacing.s) {
                    Button {
                        previewClonedVoice()
                    } label: {
                        HStack(spacing: Spacing.xs) {
                            if previewingVoice {
                                ProgressView()
                            } else {
                                Image(systemName: "play.fill")
                            }
                            Text("Preview")
                        }
                        .font(.uiBody.weight(.semibold))
                        .foregroundStyle(Color.accentText)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Color.accentTint, in: RoundedRectangle(cornerRadius: CornerRadius.medium))
                    }
                    .argoPlainButton()
                    .disabled(previewingVoice)

                    Button {
                        enrollingVoice = true
                    } label: {
                        Text("Record again")
                            .font(.uiBody.weight(.semibold))
                            .foregroundStyle(Color.textPrimary)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(Color.appBackground, in: RoundedRectangle(cornerRadius: CornerRadius.medium))
                    }
                    .argoPlainButton()
                    .disabled(previewingVoice)
                }
                Button("Delete Cloned Voice", role: .destructive) {
                    removingVoice = true
                }
                .font(.captionText.weight(.semibold))
                .frame(minHeight: 44)
                .disabled(previewingVoice)
            } else {
                Button {
                    enrollingVoice = true
                } label: {
                    Label("Clone Your Voice", systemImage: "mic.fill")
                        .font(.uiBody.weight(.semibold))
                        .foregroundStyle(Color.onAccent)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Color.accentWarm, in: RoundedRectangle(cornerRadius: CornerRadius.medium))
                }
                .argoPlainButton()
            }
            if let voicePreviewError {
                Text(voicePreviewError)
                    .font(.captionText)
                    .foregroundStyle(Color.callErrorText)
            }
        }
        .frame(maxWidth: .infinity)
        .multilineTextAlignment(.center)
        .padding(Spacing.m)
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: CornerRadius.large))
    }

    private func previewClonedVoice() {
        voicePreviewTask?.cancel()
        previewPlayer.stop()
        voicePreviewError = nil
        previewingVoice = true
        voicePreviewTask = Task {
            defer { previewingVoice = false }
            do {
                let samples = try await LocalVoiceEngines.shared.sample(.personal)
                try Task.checkCancellation()
                try await previewPlayer.play(samples)
            } catch is CancellationError {
            } catch {
                voicePreviewError = error.localizedDescription
            }
        }
    }

    private var photoCredit: LocalizedStringKey? {
        switch (person.id, page + 1) {
        case ("carl-sagan", 1): return "[Kenneth C. Zirkel](https://commons.wikimedia.org/wiki/File:Astronomer_Carl_Sagan_in_1987.jpg) · [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/) · Resized"
        case ("carl-sagan", 2): return "[University of Mount Union](https://commons.wikimedia.org/wiki/File:Carl_Sagan_(5547442771).jpg) · [CC BY 2.0](https://creativecommons.org/licenses/by/2.0/) · Resized"
        case ("marcus-aurelius", 2): return "[Livioandronico2013](https://commons.wikimedia.org/wiki/File:Portrait_of_Marcus_Aurelius_in_the_Baths_of_Diocletian_(Rome).jpg) · [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/) · Resized"
        case ("marcus-aurelius", 3): return "[Rosemania](https://commons.wikimedia.org/wiki/File:Bust_marcus_aurelius.jpg) · [CC BY 2.0](https://creativecommons.org/licenses/by/2.0/) · Resized"
        case ("marcus-aurelius", 4): return "[Allan Gluck](https://commons.wikimedia.org/wiki/File:Marcus_Aurelius_bust_gold_AD_161-180_from_Aventicum_03.jpg) · [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/) · Resized"
        case ("steve-jobs", 1): return "[Matthew Yohe (talk)](https://commons.wikimedia.org/wiki/File:Steve_Jobs_Headshot_2010-CROP.jpg) · [CC BY-SA 3.0](https://creativecommons.org/licenses/by-sa/3.0/) · Resized"
        case ("steve-jobs", 5): return "[mylerdude](https://commons.wikimedia.org/wiki/File:Stevejobs_Macworld2005.jpg) · [CC BY 2.0](https://creativecommons.org/licenses/by/2.0/) · Resized"
        default: return nil
        }
    }

    private func slides(contentMode: ContentMode) -> some View {
        let photos = person.gallery
        return TabView(selection: $page) {
            ForEach(photos.indices, id: \.self) { index in
                PersonaPhoto(person: person, fullSize: photos[index], contentMode: contentMode)
                    .accessibilityHidden(false)
                    .accessibilityLabel("\(person.name), photo \(index + 1) of \(photos.count)")
                    .tag(index)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
    }

    private var gallery: some View {
        let photos = person.gallery
        return Color.clear.aspectRatio(0.85, contentMode: .fit)
            .overlay { slides(contentMode: .fill) }
            .overlay(alignment: .top) {
                if photos.count > 1 {
                    HStack(spacing: Spacing.xs) {
                        ForEach(photos.indices, id: \.self) { index in
                            Capsule().fill(index == page ? Color.accentWarm : Color.cardBackground.opacity(0.7))
                                .frame(height: 4)
                        }
                    }
                    .padding(Spacing.m).shadow(radius: 2).allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                HStack(spacing: Spacing.s) {
                    if photos.count > 1 { Text("\(page + 1) / \(photos.count)") }
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                }
                .font(.captionText.bold()).foregroundStyle(Color.textPrimary)
                .padding(Spacing.s).background(Color.cardBackground, in: RoundedRectangle(cornerRadius: CornerRadius.medium))
                .padding(Spacing.m).allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .onTapGesture { enlarged = true }
            .clipShape(RoundedRectangle(cornerRadius: CornerRadius.large))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(person.name) photos")
            .accessibilityValue("\(page + 1) of \(photos.count)")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { enlarged = true }
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: page = min(page + 1, photos.count - 1)
                case .decrement: page = max(page - 1, 0)
                @unknown default: break
                }
            }
    }

    @ViewBuilder private var actions: some View {
        if journal?.kind != .voice {
            Button(action: startChat) {
                Label(starting ? "Starting chat…" : "Start chat", systemImage: "message.fill")
                    .frame(maxWidth: .infinity, minHeight: 48).contentShape(Rectangle())
            }
            .disabled(starting)
            .foregroundStyle(Color.onAccent)
            .background(Color.accentWarm, in: RoundedRectangle(cornerRadius: CornerRadius.medium))
            .argoPlainButton()
        }
        if journal?.kind != .text {
            Button {
                if person.isUserClone && !hasClonedVoice && neuralAvailable {
                    promptVoiceBeforeCall = true
                } else {
                    startCallNow()
                }
            } label: {
                Label("Start call", systemImage: "phone.fill")
                    .frame(maxWidth: .infinity, minHeight: 48).contentShape(Rectangle())
            }
            .foregroundStyle(Color.accentText)
            .background(Color.accentTint, in: RoundedRectangle(cornerRadius: CornerRadius.medium))
            .argoPlainButton()
        }
    }

    private var selectedCompanion: JournalCompanion {
        var selected = person
        selected.sharing = sharing
        selected.saveHistory = saveHistory
        return selected
    }

    private func startCallNow() {
        call(selectedCompanion)
    }

    private func startChat() {
        guard !starting else { return }
        starting = true
        let selected = selectedCompanion
        Task {
            defer { starting = false }
            do {
                let chat = try await chats.startConversation(
                    kind: .text, companion: selected, journalId: journal?.journalId,
                    journalTitle: journal?.journalTitle
                )
                if chat.isTemporary { temporaryChat = chat } else { savedChat = ChatRoute(chat: chat, isNew: true) }
            } catch { chatFailed = true }
        }
    }
}

private struct CloneAboutMe: View {
    @EnvironmentObject private var services: AppServices
    @State private var portrait: [UserFact]?
    @State private var failed = false
    @State private var profile: UserProfile?
    @State private var refreshID = 0

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            Text("About me").font(.uiBody.bold())
            AboutMeProfileFields(profile: profile)
            if failed {
                Button("Couldn’t load your memories. Retry") { refreshID += 1 }
                    .frame(minHeight: 44)
            } else if let facts = portrait {
                if facts.isEmpty {
                    Text("No saved facts yet. Add them in About me.").foregroundStyle(Color.textSecondary)
                }
                ForEach([UserFactCategory.identity, .goal, .work, .person, .place, .interest, .event], id: \.self) { category in
                    let items = facts.filter { $0.category == category }
                    if !items.isEmpty {
                        ThemedSection(header: category.label) {
                            ForEach(items) { fact in
                                ThemedRow { Text(fact.statement) }
                            }
                        }
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .task {
            for await value in services.profiles.profile() {
                guard !Task.isCancelled else { return }
                profile = value
            }
        }
        .task(id: refreshID) {
            failed = false
            portrait = nil
            do {
                let facts = try await services.userFacts.all()
                guard !Task.isCancelled else { return }
                portrait = UserFactsMemory.portrait(facts, now: Date())
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .aboutMeFactsChanged)) { _ in
            refreshID += 1
        }
    }
}
