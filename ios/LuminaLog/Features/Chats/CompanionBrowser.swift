import SwiftUI

struct PersonaCredit: Decodable, Hashable {
    let title: String
    let author: String
    let source: URL
    let license: String
    let licenseURL: URL?
}

struct JournalCompanion: Decodable, Identifiable, Hashable {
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
    // Session choices belong to this profile visit, never to catalog data.
    var sharing = true
    var saveHistory = true
    enum CodingKeys: String, CodingKey {
        case id, name, tagline, description, backstory, openingLine, kind, tags, avatarURL, thumbnail, credits, ageGate
        case storedImages = "images"
    }

    // Older catalog responses contain an import label in prose and tags.
    // Keep the original document key for saved chats and favorites.
    private var imported: Bool { id.hasPrefix("wengf-") }
    var portraitAsset: String {
        "Persona-" + (imported ? "imported-" + id.dropFirst(6) : id)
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
        return photos.isEmpty ? [thumbnail].compactMap { $0 } : photos
    }

    var group: String {
        switch kind {
        case "historical": return "Historical"
        case "living", "public_figure": return "Public figures"
        case "public_domain": return "Literary"
        default: return "Fictional"
        }
    }

    var included: Bool {
        guard ageGate != true else { return false }
        switch kind {
        case "original": return true
        case "historical", "public_domain", "public_figure", "living": return true
        default: return false
        }
    }
}

// Keep the Menu navigation stack intact when returning from a chat or transcript.
struct MenuPersonas: View {
    @EnvironmentObject private var services: AppServices
    @EnvironmentObject private var chrome: AppChrome
    let api: ProxyAPIClient
    @Binding var path: NavigationPath
    @State private var caller: JournalCompanion?

    var body: some View {
        if let owner = services.auth.currentUserId {
            browser(owner: owner).id(owner)
        }
    }

    private func browser(owner: String) -> some View {
        CompanionBrowser(owner: owner, api: api, chats: services.chats) { chat in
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
        .buttonStyle(.plain)
        .accessibilityValue(person.name)
        .accessibilityLabel(isFavorite ? "Remove from favorites" : "Add to favorites")
    }
}

struct CompanionBrowser: View {
    @EnvironmentObject private var services: AppServices
    let api: ProxyAPIClient
    let chats: ChatRepository
    let open: (Chat) -> Void
    let call: (JournalCompanion) -> Void
    @AppStorage private var favoriteData: Data
    private var favorites: Set<String> {
        get { (try? JSONDecoder().decode(Set<String>.self, from: favoriteData)) ?? [] }
        nonmutating set {
            if let data = try? JSONEncoder().encode(newValue) { favoriteData = data }
        }
    }

    init(owner: String, api: ProxyAPIClient, chats: ChatRepository,
         open: @escaping (Chat) -> Void, call: @escaping (JournalCompanion) -> Void) {
        _favoriteData = AppStorage(wrappedValue: Data(), "personaFavorites.v1." + owner)
        self.api = api
        self.chats = chats
        self.open = open
        self.call = call
    }

    private var favoriteBinding: Binding<Set<String>> {
        Binding(get: { favorites }, set: { favorites = $0 })
    }

    @State private var people: [JournalCompanion]?
    @State private var query = ""
    @State private var filter = "All"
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

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Spacing.m) {
                ThemedSearchField(placeholder: "Name, place or interest", text: $query)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Spacing.s) {
                        ForEach(["All", "Favorites", "Fictional", "Historical", "Public figures", "Literary"], id: \.self) { option in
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
                if let rows = people {
                    Text("\(rows.count) of \(total) personas").font(.captionText).foregroundStyle(Color.textSecondary)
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
                            .buttonStyle(.plain)
                            PersonaStarButton(person: person, favorites: favoriteBinding)
                        }
                        Divider().overlay(Color.line)
                    }
                }
                if failed {
                    Button("Couldn’t load personas. Retry") { Task { await load(reset: people == nil) } }
                } else if loading {
                    ProgressView()
                } else if more {
                    Button("Load more personas") { Task { await load(reset: false) } }
                        .onAppear { Task { await load(reset: false) } }
                }
            }
            .padding(.horizontal, Spacing.screenMargin)
            .padding(.bottom, AppTabBar.scrollBottomPadding)
        }
        .scrollDismissesKeyboard(.interactively)
        .foregroundStyle(Color.textPrimary)
        .tint(Color.accentWarm)
        .background(Color.appBackground)
        .navigationTitle("Personas")
        .navigationDestination(for: JournalCompanion.self) { person in
            PersonaProfile(person: person, favorites: favoriteBinding, chats: chats, open: open, call: call)
        }
        .task(id: selection) {
            if people != nil && selection == loadedSelection { return }
            await load(reset: true)
        }
        .refreshable { await load(reset: true) }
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
            people = previous + page.people.filter(\.included).map(\.displayCard)
            total = page.total
            more = page.more
            loadedSelection = current
        } catch {
            if token == requestID && !Task.isCancelled { failed = true }
        }
    }
}

private struct PersonaPhoto: View {
    let person: JournalCompanion
    // A nil fullSize is a directory cell. Only the first slide uses the avatar.
    let fullSize: URL?
    @State private var loaded: UIImage?

    var body: some View {
        let avatar = fullSize == nil || fullSize == person.gallery.first
        let preview = avatar ? UIImage(named: person.portraitAsset) : nil
        Color.accentTint
            .overlay {
                if let image = loaded ?? preview {
                    Image(uiImage: image).resizable()
                        .aspectRatio(contentMode: fullSize == nil ? .fill : .fit)
                } else {
                    Text(person.name.split(separator: " ").prefix(2).map { String($0.prefix(1)) }.joined())
                        .font(.sectionHeader).foregroundStyle(Color.accentText)
                }
            }
            .clipped()
            .accessibilityHidden(true)
            .task(id: self.request) {
                loaded = nil
                if avatar && preview == nil, let thumb = await CardImageLoader.load(person.thumbnail) {
                    guard !Task.isCancelled else { return }
                    loaded = thumb
                }
                let original = fullSize ?? (loaded == nil && preview == nil ? person.gallery.first : nil)
                if let original, let image = await CardImageLoader.load(original), !Task.isCancelled {
                    loaded = image
                }
            }
    }

    private var request: [URL?] { [fullSize, person.thumbnail, person.gallery.first] }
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
    let open: (Chat) -> Void
    let call: (JournalCompanion) -> Void
    @State private var page = 0
    @State private var enlarged = false
    @State private var starting = false
    @State private var chatFailed = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.m) {
                if !person.gallery.isEmpty {
                    gallery
                    if let credits = person.credits, credits.indices.contains(page) {
                        let credit = credits[page]
                        VStack(alignment: .leading, spacing: Spacing.xs) {
                            Link(credit.author, destination: credit.source)
                            HStack {
                                if let url = credit.licenseURL {
                                    Link(credit.license, destination: url)
                                } else {
                                    Text(credit.license)
                                }
                                Text("· Resized")
                            }
                        }
                        .font(.captionText).tint(Color.accentText).foregroundStyle(Color.textSecondary)
                    } else if let photoCredit {
                        Text(photoCredit).font(.captionText).tint(Color.accentText)
                    }
                } else if let portrait = UIImage(named: person.portraitAsset) {
                    Image(uiImage: portrait).resizable().scaledToFit()
                        .frame(maxWidth: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: CornerRadius.large))
                }
                Text(person.tagline).font(.uiBody).foregroundStyle(Color.textSecondary)
                Text(person.group == "Public figures" ? "Public figure portrayal" : person.group)
                    .font(.captionText).foregroundStyle(Color.accentText)
                Text(person.description).font(.journalBody)
                if let paragraphs = person.backstory, !paragraphs.isEmpty {
                    DisclosureGroup("Backstory") {
                        VStack(alignment: .leading, spacing: Spacing.m) {
                            ForEach(paragraphs, id: \.self) { Text($0).font(.journalBody) }
                        }.padding(.top, Spacing.s)
                    }
                    .font(.uiBody.bold())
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
                VStack(alignment: .leading, spacing: Spacing.s) {
                    Toggle("Share my journal context", isOn: $sharing)
                        .font(.uiBody.bold()).foregroundStyle(Color.textPrimary).frame(minHeight: 44)
                    Text(sharing ? "Allow access to your profile, memories and relevant journal entries."
                                 : "Only messages in this conversation go to the companion. You’re still signed in.")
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
                Text("“\(person.openingLine)”").font(.promptQuote)
                    .padding(Spacing.m).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: CornerRadius.large))
                Text(person.tags.joined(separator: " · ")).font(.captionText).foregroundStyle(Color.textSecondary)
            }
            .padding(.horizontal, Spacing.screenMargin)
            .padding(.bottom, AppTabBar.scrollBottomPadding)
        }
        .foregroundStyle(Color.textPrimary)
        .tint(Color.accentWarm)
        .background(Color.appBackground)
        .navigationTitle(person.name)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                PersonaStarButton(person: person, favorites: $favorites)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(isPresented: $enlarged) {
            NavigationStack {
                slides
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
        .fullScreenCover(item: $temporaryChat) { chat in
            NavigationStack {
                ChatView(chatId: chat.id, kind: .text, title: chat.title, isNew: true,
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

    private var slides: some View {
        let photos = person.gallery
        return TabView(selection: $page) {
            ForEach(photos.indices, id: \.self) { index in
                PersonaPhoto(person: person, fullSize: photos[index])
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
            .overlay { slides }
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
        Button(action: startChat) {
            Label("Start chat", systemImage: "message.fill")
                .frame(maxWidth: .infinity, minHeight: 48).contentShape(Rectangle())
        }
        .foregroundStyle(Color.onAccent)
        .background(Color.accentWarm, in: RoundedRectangle(cornerRadius: CornerRadius.medium))
        .buttonStyle(.plain)
        Button {
            var selected = person
            selected.sharing = sharing
            selected.saveHistory = saveHistory
            call(selected)
        } label: {
            Label("Start call", systemImage: "phone.fill")
                .frame(maxWidth: .infinity, minHeight: 48).contentShape(Rectangle())
        }
        .foregroundStyle(Color.accentText)
        .background(Color.accentTint, in: RoundedRectangle(cornerRadius: CornerRadius.medium))
        .buttonStyle(.plain)
    }

    private func startChat() {
        guard !starting else { return }
        starting = true
        Task { [sharing, saveHistory] in
            defer { starting = false }
            do {
                let chat = try await chats.createCompanionChat(kind: .text, name: person.name, personaId: person.id,
                                                               sharing: sharing, save: saveHistory)
                if chat.isTemporary { temporaryChat = chat } else { open(chat) }
            } catch { chatFailed = true }
        }
    }
}
