import SwiftUI

/// Routes pushed inside "What Argo knows" and cross-linked from the Concept Map.
/// A type of its own, so these destinations never clash with a parent stack's routes.
enum UserFactsRoute: Hashable {
    case fact(String)
    case entry(id: String, initialTab: JournalDetailTab)
    case voiceCall(chatId: String)
    case textChat(chatId: String, title: String, journalTitle: String?)
}

/// Shared destination builder for `UserFactsRoute` used by both `UserFactsView`
/// and `BeatInspectorSheet`.
struct UserFactsDestinationView: View {
    let route: UserFactsRoute
    @ObservedObject var viewModel: UserFactsViewModel
    let services: AppServices
    let onPrompt: (CreateEntryRequest) -> Void

    var body: some View {
        switch route {
        case .fact(let id):
            UserFactDetailView(factId: id, viewModel: viewModel)
        case .entry(let id, let initialTab):
            JournalDetailView(
                entryId: id,
                journals: services.journals,
                profiles: services.profiles,
                ai: services.ai,
                media: services.media,
                onPrompt: onPrompt,
                initialTab: initialTab
            )
        case .voiceCall(let chatId):
            VoiceCallDetailView(
                chatId: chatId,
                repository: services.chats,
                media: services.media,
                importer: services.voiceRecordingImporter
            )
        case .textChat(let chatId, let title, let journalTitle):
            ChatView(
                chatId: chatId,
                kind: .text,
                title: title,
                journalTitle: journalTitle,
                chats: services.chats,
                ai: services.ai,
                speech: services.speech
            )
        }
    }
}

/// Horizontal underline tab strip for filtering "What Argo knows" by type or category.
private struct MemoriesFilterTabBar: View {
    @Binding var selection: UserFactsViewModel.MemoryFilter
    @Namespace private var underlineNamespace

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Spacing.m) {
                        ForEach(UserFactsViewModel.MemoryFilter.allTabs) { tab in
                            tabButton(tab)
                                .id(tab.id)
                        }
                    }
                    .padding(.horizontal, Spacing.m)
                }
                .onChange(of: selection) { _, newValue in
                    withAnimation(.easeInOut(duration: 0.2)) {
                        proxy.scrollTo(newValue.id, anchor: .center)
                    }
                }
            }
            Divider()
                .overlay(Color.textSecondary.opacity(0.2))
        }
        .background(Color.appBackground)
    }

    private func tabButton(_ tab: UserFactsViewModel.MemoryFilter) -> some View {
        let isSelected = selection == tab
        return Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                selection = tab
            }
        } label: {
            VStack(spacing: Spacing.xs) {
                Text(tab.title)
                    .font(.captionText.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.accentText : Color.textSecondary)
                    .lineLimit(1)
                ZStack {
                    Color.clear.frame(height: 2.5)
                    if isSelected {
                        Rectangle()
                            .fill(Color.accentWarm)
                            .frame(height: 2.5)
                            .matchedGeometryEffect(id: "memoriesTabUnderline", in: underlineNamespace)
                    }
                }
            }
            .padding(.top, Spacing.s)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(tab.title) tab")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}

/// Settings > "What Argo knows": tabular, filterable list of facts and memories
/// extracted from journals, voice calls, text chats, and Life Story sittings.
/// Spec: docs/superpowers/specs/2026-12-02-memory-facts-v2-crosslink-design.md.
struct UserFactsView: View {

    @EnvironmentObject private var services: AppServices
    @StateObject private var viewModel: UserFactsViewModel
    private let onPrompt: (CreateEntryRequest) -> Void

    @State private var showAdd = false
    @State private var editing: UserFact?
    @State private var ending: UserFact?
    @State private var deleting: UserFact?
    @State private var showForget = false
    @State private var showHistory = false

    init(viewModel: @autoclosure @escaping () -> UserFactsViewModel,
         onPrompt: @escaping (CreateEntryRequest) -> Void = { _ in }) {
        _viewModel = StateObject(wrappedValue: viewModel())
        self.onPrompt = onPrompt
    }

    var body: some View {
        VStack(spacing: 0) {
            if viewModel.loadState == .loaded && !viewModel.isEmpty {
                MemoriesFilterTabBar(selection: $viewModel.filter)
            }
            List {
                Section { privacyRow }
                    .listRowBackground(Color.appBackground)
                    .listRowInsets(EdgeInsets(top: Spacing.s, leading: Spacing.m, bottom: Spacing.s, trailing: Spacing.m))
                content
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Color.appBackground)
            .contentMargins(.bottom, AppTabBar.scrollBottomPadding, for: .scrollContent)
            .refreshable { await viewModel.start() }
        }
        .background(Color.appBackground.ignoresSafeArea())
        .navigationTitle("What Argo knows")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showAdd = true } label: { Image(systemName: "plus") }
                    .accessibilityLabel("Add a fact")
            }
            ToolbarItem(placement: .secondaryAction) {
                Button("Forget everything", role: .destructive) { showForget = true }
            }
        }
        .task { await viewModel.appear() }
        .navigationDestination(for: UserFactsRoute.self) { route in
            UserFactsDestinationView(route: route, viewModel: viewModel, services: services, onPrompt: onPrompt)
        }
        .sheet(isPresented: $showAdd) {
            UserFactEditorView(title: "Add a memory") { draft in
                Task {
                    await viewModel.add(
                        category: draft.category,
                        subject: draft.subject,
                        statement: draft.statement,
                        validFrom: draft.validFrom,
                        importance: draft.importance,
                        memoryKind: draft.memoryKind
                    )
                }
            }
        }
        .sheet(item: $editing) { fact in
            UserFactEditorView(title: "Edit", draft: UserFactDraft(fact: fact)) { draft in
                Task {
                    await viewModel.edit(
                        fact,
                        category: draft.category,
                        subject: draft.subject,
                        statement: draft.statement,
                        validFrom: draft.validFrom,
                        importance: draft.importance,
                        memoryKind: draft.memoryKind
                    )
                }
            }
        }
        .sheet(item: $ending) { fact in
            NotTrueAnymoreSheet(fact: fact) { date in Task { await viewModel.markNotTrue(fact, endedOn: date) } }
        }
        .confirmationDialog("Delete this fact?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), titleVisibility: .visible, presenting: deleting) { fact in
            Button("Delete", role: .destructive) { Task { await viewModel.delete(fact) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Argo won't suggest it again.")
        }
        .confirmationDialog("Delete everything Argo knows?", isPresented: $showForget, titleVisibility: .visible) {
            Button("Delete everything", role: .destructive) { Task { await viewModel.forgetEverything() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This also turns off learning, so nothing comes back until you turn it on again.")
        }
        .alert("Something went wrong", isPresented: Binding(
            get: { viewModel.errorMessage != nil }, set: { if !$0 { viewModel.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(viewModel.errorMessage ?? "")
        }
    }

    // MARK: - Compact Privacy Strip

    private var privacyRow: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            if viewModel.hasConsent {
                Toggle("Learn from my journal", isOn: Binding(
                    get: { viewModel.learning },
                    set: { on in Task { await viewModel.setLearning(on) } }
                ))
                .font(.subheadline)
                .tint(Color.accentWarm)
            }
            HStack(spacing: Spacing.s) {
                Text(privacySummary)
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)
                if let progress = viewModel.progress {
                    Spacer(minLength: 4)
                    Text("\(progress.read)/\(progress.total) read")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(Color.textSecondary)
                }
            }
        }
    }

    private var privacySummary: String {
        if !viewModel.hasConsent {
            return "Argo AI is off. You can still add memories yourself."
        }
        if !viewModel.learning {
            return "Learning is paused. Existing memories are kept."
        }
        return "Encrypted on device from journals, calls, chats, and Life Story."
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        switch viewModel.loadState {
        case .loading:
            Section {
                ForEach(0..<4, id: \.self) { _ in
                    UserFactRow(fact: .placeholder)
                        .redacted(reason: .placeholder)
                        .listRowBackground(Color.appBackground)
                }
            }
        case .failed:
            Section {
                EmptyStateView(systemImage: "exclamationmark.triangle", title: "Couldn't load what Argo knows",
                               message: "Check your connection and try again.", actionTitle: "Try again") {
                    Task { await viewModel.start() }
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }
        case .loaded:
            if viewModel.isEmpty {
                Section {
                    emptyState
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            }
            if !viewModel.proposals.isEmpty {
                Section {
                    ForEach(viewModel.proposals) { fact in
                        ProposalCard(fact: fact, viewModel: viewModel)
                            .listRowBackground(Color.appBackground)
                    }
                } header: {
                    tableSectionHeader(title: "Argo noticed", systemImage: "exclamationmark.bubble")
                }
            }
            if !viewModel.isEmpty && viewModel.sections.isEmpty {
                Section {
                    Text("No items in this tab yet.")
                        .font(.captionText)
                        .foregroundStyle(Color.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, Spacing.l)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            }
            ForEach(viewModel.sections) { section in
                Section {
                    ForEach(section.facts) { fact in
                        NavigationLink(value: UserFactsRoute.fact(fact.id)) {
                            UserFactRow(fact: fact)
                        }
                        .listRowBackground(Color.appBackground)
                        .listRowInsets(EdgeInsets(top: 8, leading: Spacing.m, bottom: 8, trailing: Spacing.m))
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) { deleting = fact } label: { Label("Delete", systemImage: "trash") }
                            Button { ending = fact } label: { Label("Not true anymore", systemImage: "clock.arrow.circlepath") }
                                .tint(Color.accentWarm)
                        }
                    }
                } header: {
                    tableSectionHeader(title: section.category.label, systemImage: section.category.systemImage, count: section.facts.count)
                }
            }
            if !viewModel.history.isEmpty {
                Section {
                    DisclosureGroup("No longer true (\(viewModel.history.count))", isExpanded: $showHistory) {
                        ForEach(viewModel.history) { fact in
                            NavigationLink(value: UserFactsRoute.fact(fact.id)) {
                                HistoryRow(fact: fact, viewModel: viewModel)
                            }
                            .listRowBackground(Color.appBackground)
                        }
                    }
                    .listRowBackground(Color.appBackground)
                }
            }
        }
    }

    private func tableSectionHeader(title: String, systemImage: String, count: Int? = nil) -> some View {
        HStack(spacing: Spacing.xs) {
            Image(systemName: systemImage)
                .font(.caption2)
                .foregroundStyle(Color.accentWarm)
            Text(title.uppercased())
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Color.textSecondary)
            if let count {
                Spacer(minLength: 4)
                Text("\(count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Color.textSecondary)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var emptyState: some View {
        if !viewModel.hasEntries {
            EmptyStateView(systemImage: "person.text.rectangle", title: "Nothing yet",
                           message: "Argo learns from your entries, calls, and chats. Write or talk a bit and the people, places, and moments in your life will appear here.")
        } else if viewModel.learning && viewModel.hasConsent {
            EmptyStateView(systemImage: "person.text.rectangle", title: "Reading your journal",
                           message: "Argo is reading your journal. Facts and memories appear here as it goes.")
        } else {
            EmptyStateView(systemImage: "person.text.rectangle", title: "Nothing yet",
                           message: "Tap + to add something you want Argo to remember.")
        }
    }
}

// MARK: - Table Rows

/// Compact flat table row with left category icon, main content column, and right metadata column.
struct UserFactRow: View {
    let fact: UserFact

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.s) {
            Image(systemName: fact.category.systemImage)
                .font(.system(size: 13))
                .foregroundStyle(Color.accentWarm)
                .frame(width: 18, alignment: .center)
                .padding(.top, 3)

            VStack(alignment: .leading, spacing: 2) {
                if !fact.subject.isEmpty {
                    Text(fact.subject)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.textPrimary)
                        .lineLimit(1)
                }
                Text(fact.statement)
                    .font(.footnote)
                    .foregroundStyle(Color.textPrimary)
                    .lineLimit(3)
                Text(UserFactFormat.caption(for: fact))
                    .font(.caption2)
                    .foregroundStyle(Color.textSecondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 2) {
                Text("\(fact.importance)/10")
                    .font(.caption2.monospacedDigit().weight(fact.importance >= 7 ? .semibold : .regular))
                    .foregroundStyle(fact.importance >= 7 ? Color.accentWarm : Color.textSecondary)
                if !fact.evidence.isEmpty {
                    Text("\(fact.evidence.count) src")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(Color.textSecondary)
                }
            }
            .frame(minWidth: 34, alignment: .trailing)
            .padding(.top, 2)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct HistoryRow: View {
    let fact: UserFact
    @ObservedObject var viewModel: UserFactsViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(fact.statement).font(.footnote).foregroundStyle(Color.textSecondary)
            Text(UserFactFormat.span(for: fact)).font(.caption2).foregroundStyle(Color.textSecondary)
            if let next = fact.supersededBy.flatMap(viewModel.fact(id:)) {
                Text("Then: \(next.statement)").font(.caption2).foregroundStyle(Color.textSecondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ProposalCard: View {
    let fact: UserFact
    @ObservedObject var viewModel: UserFactsViewModel

    var body: some View {
        if let proposal = fact.proposal {
            VStack(alignment: .leading, spacing: Spacing.s) {
                Text(fact.statement).font(.footnote)
                switch proposal.kind {
                case .update:
                    Text("Your journal now says:").font(.caption2).foregroundStyle(Color.textSecondary)
                    Text(proposal.statement ?? "").font(.footnote)
                case .invalidate:
                    Text(invalidateLine(proposal)).font(.caption2).foregroundStyle(Color.textSecondary)
                }
                HStack {
                    Button(proposal.kind == .update ? "Update" : "Mark not true") {
                        Task { await viewModel.acceptProposal(fact) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color.accentWarm)
                    Button("Keep as is") { Task { await viewModel.dismissProposal(fact) } }
                        .buttonStyle(.bordered)
                }
            }
            .padding(.vertical, Spacing.xs)
        }
    }

    private func invalidateLine(_ proposal: UserFactProposal) -> String {
        let when = proposal.validTo.map { " on \(UserFactFormat.day($0))" } ?? ""
        let why = proposal.reason.map { " \($0)" } ?? ""
        return "This may have stopped being true\(when).\(why)"
    }
}

extension UserFact {
    /// Redacted placeholder for the loading state.
    static let placeholder = UserFact(
        id: "placeholder", category: .person, subject: "Someone", statement: "A fact Argo remembers about your life.",
        status: .active, origin: .extracted, userAuthored: false, evidence: [],
        firstObservedAt: Date(), lastConfirmedAt: Date(), validFrom: nil, validTo: nil,
        supersededBy: nil, proposal: nil, createdAt: Date(), updatedAt: Date(), model: "", promptVersion: 0
    )
}
