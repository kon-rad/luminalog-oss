import SwiftUI

private struct KnowledgeGraphReloadID: Equatable {
    let filter: KnowledgeGraphFilter
    let sourceEpoch: UUID
}

/// The repository is supplied only when account-scoped graph indexing is ready.
struct KnowledgeGraphView: View {
    @StateObject private var model: KnowledgeGraphViewModel
    private let repository: any KnowledgeGraphRepository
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
    @State private var selectedEntity: KnowledgeGraphEntity?
    @State private var showFullScreen = false
    /// Hidden on this branch; a later task modifies or removes both links.
    private let showsWikiAndReviewLinks = false

    init(repository: any KnowledgeGraphRepository, auth: AuthService, keys: UserKeyStore,
         currentScope: @escaping @MainActor () -> KnowledgeGraphScope?,
         onOpenSource: ((KnowledgeGraphEvidence) -> Void)? = nil) {
        _model = StateObject(wrappedValue: KnowledgeGraphViewModel(repository: repository, currentScope: currentScope))
        self.repository = repository
        self.auth = auth
        self.keys = keys
        self.onOpenSource = onOpenSource
        self.wikiGraph = repository as? any WikiGroundingAccess
    }

    var body: some View {
        VStack(spacing: 0) {
            if model.status == .ready, let graph = model.graph, graph.totalEntities > 0 {
                graphViewer(graph, height: 280)
                    .padding(.horizontal, Spacing.screenMargin)
                    .padding(.top, Spacing.s)
                graphToolbar(graph)
                    .padding(.horizontal, Spacing.screenMargin)
            }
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
                        #if DEBUG
                        state("Couldn't load your graph", model.lastErrorDetail ?? "Please try again.", retry: true)
                        #else
                        state("Couldn't load your graph", "Please try again.", retry: true)
                        #endif
                    case .ready:
                        readyContent
                    }
                }
                .padding(.horizontal, Spacing.screenMargin)
                .padding(.top, Spacing.s)
                .padding(.bottom, AppTabBar.scrollBottomPadding)
            }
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
            if status == .locked {
                useDateRange = false
                selectedEntity = nil
            }
        }
        .onChange(of: model.graph?.evidenceDateFilterAvailable) { _, available in
            if available == false { useDateRange = false }
        }
        .onDisappear { model.stop() }
        .fullScreenCover(isPresented: $showFullScreen) {
            if let graph = model.graph {
                ZStack(alignment: .topTrailing) {
                    Color(red: 0.043, green: 0.043, blue: 0.071).ignoresSafeArea()
                    graphViewer(graph, height: nil).ignoresSafeArea()
                    Button { showFullScreen = false } label: {
                        Image(systemName: "arrow.down.right.and.arrow.up.left")
                            .font(.headline).foregroundStyle(Color.onAccent)
                            .frame(width: 44, height: 44)
                            .background(Circle().fill(Color.accentWarm))
                    }
                    .padding(Spacing.m)
                    .accessibilityLabel("Exit full screen")
                }
            }
        }
        .sheet(item: $selectedEntity) { entity in
            KnowledgeGraphEntityDetailView(
                entity: entity,
                repository: repository,
                wikiGraph: wikiGraph,
                filter: model.filter,
                onFocusIn3D: { id in
                    selectedEntity = nil
                    Task { await model.focus(id) }
                },
                onSelectEntity: { next in
                    selectedEntity = next
                },
                onOpenSource: onOpenSource.map { open in
                    { evidence in
                        selectedEntity = nil
                        open(evidence)
                    }
                }
            )
        }
    }

    @ViewBuilder
    private var readyContent: some View {
        if let graph = model.graph {
            if showsWikiAndReviewLinks, let wikiGraph {
                NavigationLink {
                    PersonalWikiView(provider: GroundedPersonalWikiProvider(graph: wikiGraph))
                } label: {
                    Label("Personal Wiki", systemImage: "book.closed")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                .accessibilityIdentifier("knowledgeGraph.openPersonalWiki")
            }
            if showsWikiAndReviewLinks {
                NavigationLink {
                    GraphReviewListView(auth: auth, keys: keys, accountID: graph.scope.accountID)
                } label: {
                    Label("Review suggestions", systemImage: "checkmark.bubble")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                .accessibilityIdentifier("knowledgeGraph.reviewSuggestions")
            }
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
                typeChips
                filterControls(evidenceDatesAvailable: graph.evidenceDateFilterAvailable)
                if model.filter == KnowledgeGraphFilter() {
                    state("No graph yet", "Memories from your journal will appear here.", retry: false)
                } else {
                    state("No matching entities", "Change the filters to see more of your graph.", retry: false)
                }
            } else {
                if model.isFocused {
                    Button("Show all") { Task { await model.loadOverview() } }
                        .frame(minHeight: 44)
                }
                ThemedSearchField(placeholder: "Search people, places and topics", text: $model.searchText)
                    .accessibilityIdentifier("knowledgeGraph.search")
                typeChips
                filterControls(evidenceDatesAvailable: graph.evidenceDateFilterAvailable)
                Text("Entities")
                    .font(.headline).foregroundStyle(Color.textPrimary)
                ForEach(model.entities) { entity in
                    Button { selectedEntity = entity } label: {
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

    private func graphViewer(_ graph: KnowledgeGraphSnapshot, height: CGFloat?) -> some View {
        KnowledgeGraphWebView(snapshot: graph, reduceMotion: reduceMotion,
                              resetToken: resetToken,
                              onEntity: { id in
                                  if let tapped = graph.entities.first(where: { $0.id == id })
                                      ?? model.entities.first(where: { $0.id == id }) {
                                      showFullScreen = false
                                      selectedEntity = tapped
                                  } else {
                                      Task { await model.focus(id) }
                                  }
                              },
                              onEdge: { id in Task { await model.inspect(id) } })
            .frame(height: height)
            .frame(maxHeight: height == nil ? .infinity : nil)
            .clipShape(RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous))
            .accessibilityHidden(true)
    }

    private func graphToolbar(_ graph: KnowledgeGraphSnapshot) -> some View {
        HStack(spacing: Spacing.m) {
            Text("Showing \(graph.entities.count) of \(graph.totalEntities) entities")
                .font(.captionText).foregroundStyle(Color.textSecondary)
            Spacer()
            Button("Reset view") { resetToken += 1 }
                .font(.captionText.weight(.semibold))
                .foregroundStyle(Color.accentWarm)
                .frame(minHeight: 44)
                .accessibilityIdentifier("knowledgeGraph.resetView")
            Button { showFullScreen = true } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.captionText.weight(.semibold))
                    .foregroundStyle(Color.accentWarm)
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("Full screen")
            .accessibilityIdentifier("knowledgeGraph.fullScreen")
        }
    }

    private var typeChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Spacing.s) {
                FilterChip(title: "All", isSelected: model.filter.kind == nil,
                           action: { model.filter.kind = nil })
                ForEach(model.availableKinds, id: \.self) { kind in
                    FilterChip(title: kind.capitalized, isSelected: model.filter.kind == kind,
                               action: { model.filter.kind = kind })
                }
            }
            .padding(.vertical, Spacing.xs)
        }
        .scrollClipDisabled()
        .accessibilityIdentifier("knowledgeGraph.typeFilter")
    }

    private func filterControls(evidenceDatesAvailable: Bool) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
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

@MainActor
private struct KnowledgeGraphEntityDetailView: View {
    let entity: KnowledgeGraphEntity
    let repository: any KnowledgeGraphRepository
    let wikiGraph: (any WikiGroundingAccess)?
    let filter: KnowledgeGraphFilter
    let onFocusIn3D: (String) -> Void
    let onSelectEntity: (KnowledgeGraphEntity) -> Void
    let onOpenSource: ((KnowledgeGraphEvidence) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var neighborhood: KnowledgeGraphSnapshot?
    @State private var facts: [PersonalWikiSnapshot.Fact] = []
    @State private var ownerNotes: String = ""
    @State private var loading = true
    @State private var loadFailed = false
    @State private var expandedEdgeID: String?
    @State private var edgeEvidence: [String: [KnowledgeGraphEvidence]] = [:]
    @State private var loadingEdgeID: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.m) {
                    headerCard
                    if loading {
                        ProgressView("Loading connections…")
                            .frame(maxWidth: .infinity, minHeight: 120)
                    } else if loadFailed {
                        Text("Couldn't load details for this entity.")
                            .foregroundStyle(Color.textSecondary)
                    } else {
                        memoriesSection
                        connectionsSection
                        if !ownerNotes.isEmpty {
                            notesSection
                        }
                    }
                }
                .padding(.horizontal, Spacing.screenMargin)
                .padding(.vertical, Spacing.m)
            }
            .background(Color.appBackground.ignoresSafeArea())
            .navigationTitle(entity.label)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .task(id: entity.id) {
                await loadDetails()
            }
        }
    }

    private var directEdges: [KnowledgeGraphEdge] {
        guard let neighborhood else { return [] }
        var seen = Set<String>()
        var result: [KnowledgeGraphEdge] = []
        for edge in neighborhood.edges {
            guard edge.source == entity.id || edge.target == entity.id else { continue }
            let otherID = edge.source == entity.id ? edge.target : edge.source
            guard otherID != entity.id else { continue }
            let key = "\(otherID)|\(edge.predicate.lowercased())"
            if seen.insert(key).inserted {
                result.append(edge)
            }
        }
        return result.sorted { lhs, rhs in
            let lOther = lhs.source == entity.id ? lhs.target : lhs.source
            let rOther = rhs.source == entity.id ? rhs.target : rhs.source
            let lName = neighborhood.entities.first(where: { $0.id == lOther })?.label ?? ""
            let rName = neighborhood.entities.first(where: { $0.id == rOther })?.label ?? ""
            if lName != rName {
                return lName.localizedCaseInsensitiveCompare(rName) == .orderedAscending
            }
            return lhs.predicate < rhs.predicate
        }
    }

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack {
                Text(entity.kind.capitalized)
                    .font(.captionText)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.accentWarm.opacity(0.16)))
                    .foregroundStyle(Color.accentWarm)
                Spacer()
                Button {
                    onFocusIn3D(entity.id)
                } label: {
                    Label("Focus in 3D", systemImage: "scope")
                        .font(.captionText)
                }
                .buttonStyle(.bordered)
            }
            Text(entity.label)
                .font(.title3.weight(.semibold))
                .foregroundStyle(Color.textPrimary)
            if neighborhood != nil {
                let count = directEdges.count
                Text(count == 1 ? "1 connection" : "\(count) connections")
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)
            }
        }
        .padding(Spacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: CornerRadius.large).fill(Color.cardBackground))
    }

    @ViewBuilder
    private var memoriesSection: some View {
        if !facts.isEmpty {
            VStack(alignment: .leading, spacing: Spacing.s) {
                Text("Memories")
                    .font(.headline)
                    .foregroundStyle(Color.textPrimary)
                ForEach(facts, id: \.id) { fact in
                    HStack(alignment: .top, spacing: Spacing.s) {
                        Image(systemName: fact.status == .current ? "sparkle" : "clock")
                            .font(.system(size: 12))
                            .foregroundStyle(fact.status == .current ? Color.accentWarm : Color.textSecondary)
                            .padding(.top, 3)
                        Text(fact.statement)
                            .font(.uiBody)
                            .foregroundStyle(Color.textPrimary)
                    }
                    .padding(Spacing.m)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: CornerRadius.large).fill(Color.cardBackground))
                }
            }
        }
    }

    private var connectionsSection: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text("Connections")
                .font(.headline)
                .foregroundStyle(Color.textPrimary)
            let edges = directEdges
            if edges.isEmpty {
                Text("No direct connections yet.")
                    .font(.uiBody)
                    .foregroundStyle(Color.textSecondary)
                    .padding(Spacing.m)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: CornerRadius.large).fill(Color.cardBackground))
            } else {
                ForEach(edges) { edge in
                    connectionCard(edge)
                }
            }
        }
    }

    private func connectionCard(_ edge: KnowledgeGraphEdge) -> some View {
        let otherID = edge.source == entity.id ? edge.target : edge.source
        let otherEntity = neighborhood?.entities.first(where: { $0.id == otherID })
        let otherName = otherEntity?.label ?? "Unknown"
        let isExpanded = expandedEdgeID == edge.id

        return VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(spacing: Spacing.s) {
                Button {
                    Task { await toggleEvidence(for: edge) }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(otherName)
                            .font(.uiBody.weight(.medium))
                            .foregroundStyle(Color.textPrimary)
                        Text(edge.predicate)
                            .font(.captionText)
                            .foregroundStyle(Color.textSecondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if let otherEntity {
                    Button {
                        onSelectEntity(otherEntity)
                    } label: {
                        Image(systemName: "arrow.right.circle")
                            .font(.system(size: 18))
                            .foregroundStyle(Color.accentWarm)
                            .frame(minWidth: 36, minHeight: 36)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open \(otherEntity.label)")
                }
            }

            if isExpanded {
                Divider()
                if loadingEdgeID == edge.id {
                    ProgressView()
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if let items = edgeEvidence[edge.id], !items.isEmpty {
                    ForEach(items) { item in
                        VStack(alignment: .leading, spacing: Spacing.xs) {
                            Text(item.title)
                                .font(.captionText.weight(.semibold))
                                .foregroundStyle(Color.textSecondary)
                            Text(item.excerpt)
                                .font(.uiBody)
                                .foregroundStyle(Color.textPrimary)
                            if let onOpenSource {
                                Button("Open source") { onOpenSource(item) }
                                    .font(.captionText.weight(.medium))
                                    .padding(.top, 2)
                            }
                        }
                    }
                } else {
                    Text("No source excerpt available.")
                        .font(.captionText)
                        .foregroundStyle(Color.textSecondary)
                }
            }
        }
        .padding(Spacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: CornerRadius.large).fill(Color.cardBackground))
    }

    private var notesSection: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text("Your Notes")
                .font(.headline)
                .foregroundStyle(Color.textPrimary)
            Text(ownerNotes)
                .font(.uiBody)
                .foregroundStyle(Color.textPrimary)
                .padding(Spacing.m)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: CornerRadius.large).fill(Color.cardBackground))
        }
    }

    private func loadDetails() async {
        loading = true
        loadFailed = false
        neighborhood = nil
        facts = []
        ownerNotes = ""
        expandedEdgeID = nil
        edgeEvidence = [:]
        do {
            try await repository.publishNeighborhood(entityID: entity.id, filter: filter, limit: 40) { snapshot in
                neighborhood = snapshot
            }
            if let wikiGraph {
                let provider = GroundedPersonalWikiProvider(graph: wikiGraph)
                try? await provider.publishSnapshot(includeFullSources: false) { snapshot in
                    if let page = snapshot.pages.first(where: { $0.entityID == entity.id }) {
                        facts = page.facts.filter { $0.status != .rejected }
                        ownerNotes = page.ownerNotes
                    }
                }
            }
            loading = false
        } catch {
            loadFailed = true
            loading = false
        }
    }

    private func toggleEvidence(for edge: KnowledgeGraphEdge) async {
        if expandedEdgeID == edge.id {
            expandedEdgeID = nil
            return
        }
        expandedEdgeID = edge.id
        if edgeEvidence[edge.id] != nil { return }
        loadingEdgeID = edge.id
        do {
            try await repository.publishEvidence(edgeID: edge.id, filter: filter) { result in
                edgeEvidence[edge.id] = result.items
            }
        } catch {
            edgeEvidence[edge.id] = []
        }
        loadingEdgeID = nil
    }
}
