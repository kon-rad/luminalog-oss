import SwiftUI

struct AboutMeView: View {
    @StateObject var viewModel: UserFactsViewModel
    let profile: UserProfile?
    let onPrompt: (CreateEntryRequest) -> Void
    @EnvironmentObject private var services: AppServices
    @State private var adding = false
    @State private var now = Date()
    @State private var refreshID = 0

    var body: some View {
        let facts = UserFactsMemory.portrait(viewModel.facts, now: now)
        let openings = Set(UserFactsMemory.aboutMe(viewModel.facts, now: now).map(\.id))
        ThemedScroll {
            Text("Based on saved Memory. Tap a statement to see sources or correct it everywhere in Memory. Starred facts go into regular chats and calls.")
                .font(.subheadline).foregroundStyle(Color.textSecondary)
            AboutMeProfileFields(profile: profile)
            switch viewModel.loadState {
            case .loading:
                EmptyView()
            case .failed:
                Button("Couldn’t load your profile. Retry") { Task { await reload() } }
            case .loaded:
                if !viewModel.learning { Text("Memory learning is paused.") }
                if facts.isEmpty { Text("Add a fact you want Argo to remember.") }
                ForEach([UserFactCategory.identity, .goal, .work, .person, .place, .interest, .event], id: \.self) { category in
                    let items = facts.filter { $0.category == category }
                    if !items.isEmpty {
                        ThemedSection(header: category.label) {
                            ForEach(items) { fact in
                                NavigationLink(value: UserFactsRoute.fact(fact.id)) {
                                    ThemedRow {
                                        HStack {
                                            Text(fact.statement).multilineTextAlignment(.leading)
                                                .foregroundStyle(Color.textPrimary)
                                            Spacer()
                                            if openings.contains(fact.id) {
                                                Image(systemName: "star.fill").foregroundStyle(Color.accentWarm)
                                                    .accessibilityLabel("Included in regular chats and calls")
                                            }
                                            Image(systemName: "chevron.right").foregroundStyle(Color.textSecondary)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            if let error = viewModel.errorMessage { Text(error).foregroundStyle(.red) }
        }
        .overlay {
            if viewModel.loadState == .loading { ProgressView().allowsHitTesting(false) }
        }
        .navigationTitle("About me")
        .toolbar {
            Button("Add fact", systemImage: "plus") { adding = true }
                .disabled(viewModel.loadState != .loaded)
        }
        // appear() also runs extraction. Viewing the profile must only read.
        .task(id: refreshID) { await reload() }
        .onReceive(NotificationCenter.default.publisher(for: .aboutMeFactsChanged)) { _ in
            refreshID += 1
        }
        .refreshable { await reload() }
        .navigationDestination(for: UserFactsRoute.self) { route in
            UserFactsDestinationView(route: route, viewModel: viewModel, services: services, onPrompt: onPrompt)
        }
        .sheet(isPresented: $adding) {
            UserFactEditorView(title: "Add a fact") { draft in
                Task {
                    await viewModel.add(category: draft.category, subject: draft.subject,
                                        statement: draft.statement, validFrom: draft.validFrom,
                                        importance: draft.importance, memoryKind: draft.memoryKind)
                    now = Date()
                }
            }
        }
    }

    private func reload() async {
        await viewModel.load()
        now = Date()
    }
}

struct AboutMeProfileFields: View {
    let profile: UserProfile?

    var body: some View {
        if let biography = profile?.biography, !biography.isEmpty {
            ThemedSection(header: "My biography") {
                ThemedRow { Text(biography) }
            }
        }
        if let details = profile?.details {
            let fields = [details.goals, details.work, details.location, details.hobbies, details.dailyHabits]
            let labels = ["Goals", "Work", "Location", "Hobbies", "Daily habits"]
            if fields.contains(where: { !($0 ?? "").isEmpty }) {
                ThemedSection(header: "From my profile") {
                    ForEach(fields.indices, id: \.self) { i in
                        if let text = fields[i], !text.isEmpty {
                            ThemedRow { Text("\(labels[i]): \(text)") }
                        }
                    }
                }
            }
        }
    }
}
