import SwiftUI

struct JournalCompanion: Decodable, Identifiable {
    let id: String
    let name: String
    let tagline: String
    let description: String
    let openingLine: String
    let kind: String
    let tags: [String]
    let avatarURL: URL?
    let images: [URL]
}

struct CompanionDirectory: Hashable {}

struct CompanionBrowser: View {
    @EnvironmentObject private var services: AppServices
    let api: ProxyAPIClient
    let chats: ChatRepository
    let open: (Chat) -> Void
    let call: (JournalCompanion) -> Void
    @State private var people: [JournalCompanion]?
    @State private var query = ""
    @State private var expanded: String?
    @State private var requiresVault = false
    @State private var failed = false
    @State private var starting = false
    @State private var chatFailed = false

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Spacing.m) {
                Text("Talk to a fictional companion or an AI portrayal of a historical figure. Only this conversation is shared with the AI.")
                    .font(.uiBody).foregroundStyle(Color.textSecondary)
                ThemedSearchField(placeholder: "Name, place or interest", text: $query)
                if let people {
                    let matches = people.filter {
                        query.isEmpty || ([$0.name, $0.tagline, $0.description, $0.kind] + $0.tags)
                            .joined(separator: " ").localizedCaseInsensitiveContains(query)
                    }
                    if matches.isEmpty { Text("No companions found.") }
                    ForEach(matches) { person in
                        card(person)
                        Divider()
                    }
                } else if requiresVault {
                    Text("Companions require a portable vault account.")
                } else if failed {
                    Button("Couldn’t load companions. Try again") { Task { await load() } }
                } else {
                    ProgressView()
                }
            }
            .padding()
            .padding(.bottom, AppTabBar.scrollBottomPadding)
        }
        .background(Color.appBackground)
        .navigationTitle("Companions")
        .task { if people == nil { await load() } }
        .alert("Couldn’t start this chat. Check that your vault is unlocked and try again.", isPresented: $chatFailed) {
            Button("OK") {}
        }
    }

    private func load() async {
        failed = false
        do {
            guard let router = services.vaultRouter, try await router.vault() != nil else {
                requiresVault = true
                return
            }
            people = try await api.get(path: "/v1/personas/companions")
        }
        catch { failed = true }
    }

    private func card(_ person: JournalCompanion) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Button {
                expanded = expanded == person.id ? nil : person.id
            } label: {
                HStack {
                    AsyncImage(url: person.avatarURL ?? person.images.first) { phase in
                        if let image = phase.image {
                            image.resizable().scaledToFill()
                        } else {
                            Text(person.name.split(separator: " ").prefix(2).map { String($0.prefix(1)) }.joined())
                                .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.accentColor.opacity(0.12))
                        }
                    }.frame(width: 48, height: 48).clipShape(Circle()).accessibilityHidden(true)
                    VStack(alignment: .leading) {
                        Text(person.name).bold().foregroundStyle(Color.textPrimary)
                        Text(person.tagline).foregroundStyle(Color.textSecondary)
                        Text(person.kind == "historical" ? "Historical portrayal" : "Fictional").font(.caption)
                    }
                    Spacer()
                    Image(systemName: expanded == person.id ? "chevron.up" : "chevron.down")
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            if expanded == person.id {
                Text(person.description)
                Text("“\(person.openingLine)”").italic()
                if !person.images.isEmpty {
                    ScrollView(.horizontal) {
                        HStack {
                            ForEach(person.images, id: \.self) { url in
                                AsyncImage(url: url) { image in image.resizable().scaledToFit() }
                                    placeholder: { ProgressView() }.frame(height: 160)
                            }
                        }
                    }
                }
                HStack {
                    Button {
                        starting = true
                        Task {
                            defer { starting = false }
                            do {
                                let chat = try await chats.createCompanionChat(kind: .text, name: person.name, personaId: person.id)
                                open(chat)
                            } catch { chatFailed = true }
                        }
                    } label: { Label("Chat", systemImage: "message").frame(minHeight: 44) }
                    Button { call(person) } label: { Label("Call", systemImage: "phone").frame(minHeight: 44) }
                }.buttonStyle(.bordered).disabled(starting)
            }
        }
    }
}
