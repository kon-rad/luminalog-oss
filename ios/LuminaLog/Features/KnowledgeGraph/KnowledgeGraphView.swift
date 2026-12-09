import SwiftUI

private struct KnowledgeGraphReloadID: Equatable {
    let filter: KnowledgeGraphFilter
    let sourceEpoch: UUID
}

/// The repository is supplied only when account-scoped graph indexing is ready.
struct KnowledgeGraphView: View {
    @StateObject private var model: KnowledgeGraphViewModel
    private let auth: AuthService
    private let keys: UserKeyStore
    private let onOpenSource: ((KnowledgeGraphEvidence) -> Void)?
    private let wikiGraph: (any WikiGroundingAccess)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var resetToken = 0
    @State private var useDateRange = false
    @State private var startDate = Calendar.current.date(byAdding: .year, value: -1, to: Date()) ?? Date()
    @State private var endDate = Date()

    init(repository: any KnowledgeGraphRepository, auth: AuthService, keys: UserKeyStore,
         currentScope: @escaping @MainActor () -> KnowledgeGraphScope?,
         onOpenSource: ((KnowledgeGraphEvidence) -> Void)? = nil) {
        _model = StateObject(wrappedValue: KnowledgeGraphViewModel(repository: repository, currentScope: currentScope))
        self.auth = auth
        self.keys = keys
        self.onOpenSource = onOpenSource
        self.wikiGraph = repository as? any WikiGroundingAccess
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.m) {
                switch model.status {
                case .loading:
                    ProgressView("Loading your graph")
                        .frame(maxWidth: .infinity, minHeight: 240)
                case .indexing:
                    state("Your graph is being prepared", "Your journal is being indexed.", retry: true)
                case .locked:
                    state("Graph locked", "Unlock your journal to view your graph.", retry: true)
                case .failed:
                    state("Couldn't load your graph", "Please try again.", retry: true)
                case .ready:
                    readyContent
                }
            }
            .padding(.horizontal, Spacing.screenMargin)
            .padding(.top, Spacing.s)
            .padding(.bottom, AppTabBar.scrollBottomPadding)
        }
        .background(Color.appBackground.ignoresSafeArea())
        .navigationTitle("Knowledge Graph")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: KnowledgeGraphReloadID(filter: model.filter, sourceEpoch: model.refreshID)) {
            do { try await Task.sleep(nanoseconds: 150_000_000) } catch { return }
            await model.loadOverview()
        }
        .task {
            for await _ in auth.authStateStream() {
                if Task.isCancelled { break }
                model.checkScope()
            }
        }
        .task(id: model.searchText) {
            do { try await Task.sleep(nanoseconds: 250_000_000) } catch { return }
            await model.search(reset: true)
        }
        .onChange(of: scenePhase) { _, _ in model.checkScope() }
        .onChange(of: model.status) { _, status in
            if status == .locked { useDateRange = false }
        }
        .onChange(of: model.graph?.evidenceDateFilterAvailable) { _, available in
            if available == false { useDateRange = false }
        }
        .onDisappear { model.stop() }
    }

    @ViewBuilder
    private var readyContent: some View {
        if let graph = model.graph {
            if let wikiGraph {
                NavigationLink {
                    PersonalWikiView(provider: GroundedPersonalWikiProvider(graph: wikiGraph))
                } label: {
                    Label("Personal Wiki", systemImage: "book.closed")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                .accessibilityIdentifier("knowledgeGraph.openPersonalWiki")
            }
            NavigationLink {
                GraphReviewListView(auth: auth, keys: keys, accountID: graph.scope.accountID)
            } label: {
                Label("Review suggestions", systemImage: "checkmark.bubble")
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            .accessibilityIdentifier("knowledgeGraph.reviewSuggestions")
            filterControls(evidenceDatesAvailable: graph.evidenceDateFilterAvailable)
            if let count = graph.uncertainRelationshipCount, count > 0 {
                Text(count == 1
                     ? "1 relationship is hidden because its dates are uncertain."
                     : "\(count) relationships are hidden because their dates are uncertain.")
                    .font(.captionText).foregroundStyle(Color.textSecondary)
                    .accessibilityIdentifier("knowledgeGraph.temporalUncertainty")
            } else if graph.uncertainRelationshipCount == nil && model.filter.asOf != nil {
                Text("Temporal completeness has not been verified.")
                    .font(.captionText).foregroundStyle(Color.textSecondary)
                    .accessibilityIdentifier("knowledgeGraph.temporalUncertainty")
            }
            if graph.totalEntities == 0 {
                if model.filter == KnowledgeGraphFilter() {
                    state("No graph yet", "Memories from your journal will appear here.", retry: false)
                } else {
                    state("No matching entities", "Change the filters to see more of your graph.", retry: false)
                }
            } else {
                KnowledgeGraphWebView(snapshot: graph, reduceMotion: reduceMotion,
                                      resetToken: resetToken,
                                      onEntity: { id in Task { await model.focus(id) } },
                                      onEdge: { id in Task { await model.inspect(id) } })
                    .frame(height: 320)
                    .clipShape(RoundedRectangle(cornerRadius: CornerRadius.large))
                    .accessibilityHidden(true)
                HStack {
                    Text("Showing \(graph.entities.count) of \(graph.totalEntities) entities")
                        .font(.captionText).foregroundStyle(Color.textSecondary)
                    Spacer()
                    Button("Reset view") { resetToken += 1 }
                        .frame(minHeight: 44)
                }
                if model.isFocused {
                    Button("Show all") { Task { await model.loadOverview() } }
                        .frame(minHeight: 44)
                }
                TextField("Search people, places and topics", text: $model.searchText)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("knowledgeGraph.search")
                Text("Entities")
                    .font(.headline).foregroundStyle(Color.textPrimary)
                ForEach(model.entities) { entity in
                    Button { Task { await model.focus(entity.id) } } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(entity.label).foregroundStyle(Color.textPrimary)
                                Text(entity.kind).font(.captionText).foregroundStyle(Color.textSecondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(Color.textSecondary)
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                if model.nextCursor != nil {
                    Button("Load more") { Task { await model.search(reset: false) } }
                        .disabled(model.isLoadingPage)
                        .frame(minHeight: 44)
                }
                if !graph.edges.isEmpty {
                    Text("Relationships")
                        .font(.headline).foregroundStyle(Color.textPrimary)
                    ForEach(graph.edges) { edge in
                        Button { Task { await model.inspect(edge.id) } } label: {
                            Text(relationshipLabel(edge, graph: graph))
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
                if let title = model.evidenceTitle {
                    Text(title).font(.headline).foregroundStyle(Color.textPrimary)
                    if model.selectedEvidence.isEmpty {
                        Text("No source is currently available.").foregroundStyle(Color.textSecondary)
                    }
                    ForEach(model.selectedEvidence) { evidence in
                        VStack(alignment: .leading, spacing: Spacing.xs) {
                            Text(evidence.title).font(.headline)
                            Text(evidence.excerpt).foregroundStyle(Color.textSecondary)
                            if let onOpenSource {
                                Button("Open source") { model.openEvidence(evidence, perform: onOpenSource) }
                                    .frame(minHeight: 44)
                            }
                        }
                    }
                }
                if model.evidenceUnavailable {
                    Text("Source evidence isn't available for this selection.")
                        .foregroundStyle(Color.textSecondary)
                }
            }
        }
    }

    private func filterControls(evidenceDatesAvailable: Bool) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Picker("Entity type", selection: $model.filter.kind) {
                Text("All types").tag(Optional<String>.none)
                ForEach(model.availableKinds, id: \.self) { kind in
                    Text(kind).tag(Optional(kind))
                }
            }
            .accessibilityIdentifier("knowledgeGraph.typeFilter")
            if evidenceDatesAvailable {
                Toggle("Filter by recorded source date", isOn: $useDateRange)
                    .accessibilityIdentifier("knowledgeGraph.evidenceDateFilter")
                    .onChange(of: useDateRange) { _, _ in updateDateFilter() }
                if useDateRange {
                    DatePicker("From", selection: $startDate, in: ...endDate, displayedComponents: .date)
                        .onChange(of: startDate) { _, _ in updateDateFilter() }
                    DatePicker("Through", selection: $endDate, in: startDate..., displayedComponents: .date)
                        .onChange(of: endDate) { _, _ in updateDateFilter() }
                }
            }
        }
        .padding(Spacing.m)
        .background(RoundedRectangle(cornerRadius: CornerRadius.large).fill(Color.cardBackground))
    }

    private func updateDateFilter() {
        var updated = model.filter
        if useDateRange {
            updated.from = Calendar.current.startOfDay(for: startDate)
            updated.until = Calendar.current.date(byAdding: .day, value: 1,
                                                  to: Calendar.current.startOfDay(for: endDate))
        } else {
            updated.from = nil
            updated.until = nil
        }
        model.filter = updated
    }

    private func relationshipLabel(_ edge: KnowledgeGraphEdge, graph: KnowledgeGraphSnapshot) -> String {
        let source = graph.entities.first(where: { $0.id == edge.source })?.label ?? "Unknown"
        let target = graph.entities.first(where: { $0.id == edge.target })?.label ?? "Unknown"
        return "\(source) \(edge.predicate) \(target)"
    }

    private func state(_ title: String, _ message: String, retry: Bool) -> some View {
        VStack(spacing: Spacing.m) {
            Text(title).font(.headline).foregroundStyle(Color.textPrimary)
            Text(message).foregroundStyle(Color.textSecondary).multilineTextAlignment(.center)
            if retry {
                Button("Retry") { Task { await model.loadOverview() } }.frame(minHeight: 44)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 240)
    }
}
