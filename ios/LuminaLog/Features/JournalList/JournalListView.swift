import SwiftUI

/// Journal list screen (design §3): type-filterable, date-grouped archive of
/// all entries with infinite scroll. Search is handled by `SearchView`.
struct JournalListView: View {
    @Environment(\.isActiveTab) private var isActiveTab

    @StateObject private var viewModel: JournalListViewModel
    @ObservedObject private var localDrafts: DraftStore
    private let currentUserId: String?

    /// Opens the Create flow from a detail-screen prompt card.
    let onPrompt: (CreateEntryRequest) -> Void

    // Retained for the Journal Detail navigation destination.
    private let journals: JournalRepository
    private let profiles: ProfileRepository
    private let ai: AIService
    private let media: MediaUploader
    private let onRetryProcessing: ((String) -> Void)?
    private let onStartJournalChat: ((String, String, ChatKind) -> Void)?

    init(
        journals: JournalRepository,
        profiles: ProfileRepository,
        ai: AIService,
        media: MediaUploader,
        drafts: DraftStore? = nil,
        currentUserId: String? = nil,
        onPrompt: @escaping (CreateEntryRequest) -> Void,
        onRetryProcessing: ((String) -> Void)? = nil,
        onStartJournalChat: ((String, String, ChatKind) -> Void)? = nil
    ) {
        _viewModel = StateObject(wrappedValue: JournalListViewModel(journals: journals))
        _localDrafts = ObservedObject(wrappedValue: drafts ?? DraftStore())
        self.currentUserId = currentUserId
        self.journals = journals
        self.profiles = profiles
        self.ai = ai
        self.media = media
        self.onPrompt = onPrompt
        self.onRetryProcessing = onRetryProcessing
        self.onStartJournalChat = onStartJournalChat
    }

    @State private var isSearchPresented = false
    @State private var isMapPresented = false
    @State private var isInsightsPresented = false

    /// Changes when the user taps this tab's icon; the stack returns to its first page.
    @Environment(\.tabResetToken) private var tabResetToken
    @State private var path = NavigationPath()

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Spacing.cardGap, pinnedViews: []) {
                    filterChips
                        .padding(.bottom, Spacing.s)

                    content
                }
                .padding(.horizontal, Spacing.screenMargin)
                .padding(.bottom, AppTabBar.scrollBottomPadding)
            }
            .background(Color.appBackground.ignoresSafeArea())
            .navigationTitle("Journal")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        isSearchPresented = true
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .accessibilityLabel("Search journal")
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        isMapPresented = true
                    } label: {
                        Image(systemName: "circle.hexagongrid")
                    }
                    .accessibilityLabel("Open journal map")
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        isInsightsPresented = true
                    } label: {
                        Image(systemName: "chart.bar.xaxis")
                    }
                    .accessibilityLabel("Journal insights")
                }
            }
            .navigationDestination(for: JournalDetailRoute.self) { route in
                JournalDetailView(
                    entryId: route.entryId,
                    journals: journals,
                    profiles: profiles,
                    ai: ai,
                    media: media,
                    onPrompt: onPrompt,
                    onRetryProcessing: onRetryProcessing,
                    onStartJournalChat: onStartJournalChat
                )
            }
            .fullScreenCover(isPresented: $isSearchPresented) {
                SearchView(
                    ai: ai,
                    journals: journals,
                    profiles: profiles,
                    media: media,
                    onPrompt: onPrompt,
                    onRetryProcessing: onRetryProcessing
                )
            }
            .fullScreenCover(isPresented: $isMapPresented) {
                JournalConstellationView(
                    journals: journals,
                    profiles: profiles,
                    ai: ai,
                    media: media,
                    onPrompt: onPrompt,
                    onRetryProcessing: onRetryProcessing
                )
            }
            .fullScreenCover(isPresented: $isInsightsPresented) {
                InsightsView(journals: journals)
            }
        }
        .onChange(of: tabResetToken) { _, _ in path = NavigationPath() }
        .task(id: isActiveTab) {
            guard isActiveTab else { viewModel.stop(); return }
            await viewModel.start()
        }
    }

    // MARK: - Content states

    private var pendingDrafts: [DraftEntry] {
        guard let currentUserId else { return [] }
        let existing = Set(viewModel.entries.map(\.id))
        return localDrafts.drafts.filter { draft in
            guard draft.handedOff, draft.ownerUserId == currentUserId,
                  !existing.contains(draft.draftId) else { return false }
            switch viewModel.filter {
            case .all: return true
            case .withPrompt: return draft.promptText != nil
            case .type(let type):
                return draft.savedEntry?.type == type
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if viewModel.isLoadingFilter && pendingDrafts.isEmpty {
            ProgressView("Loading entries…")
                .frame(maxWidth: .infinity)
                .padding(.vertical, Spacing.m)
        } else if viewModel.isLoadingFirstPage && pendingDrafts.isEmpty {
            skeletonRows
        } else if viewModel.loadFailed && viewModel.displayedEntries.isEmpty && pendingDrafts.isEmpty {
            EmptyStateView(
                systemImage: "wifi.exclamationmark",
                title: "Couldn't load your journal",
                message: "Something went wrong loading your entries. Check your connection and try again.",
                actionTitle: "Retry",
                action: { Task { await viewModel.selectFilter(viewModel.filter) } }
            )
        } else if viewModel.entries.isEmpty && pendingDrafts.isEmpty {
            EmptyStateView(
                systemImage: "book.closed",
                title: "No entries yet",
                message: "Your journal is waiting for its first page. Capture a thought, a moment, or a voice note."
            )
        } else if viewModel.isFilteredEmpty && pendingDrafts.isEmpty {
            EmptyStateView(
                systemImage: "line.3.horizontal.decrease.circle",
                title: "No matches",
                message: "Nothing in your journal matches this filter."
            )
        } else {
            entrySections
            if viewModel.isLoadingNextPage {
                paginationFooter
            }
        }
    }

    private var skeletonRows: some View {
        ForEach(0..<5, id: \.self) { _ in
            EntryRow(entry: .skeletonPlaceholder, showsTime: true)
                .redacted(reason: .placeholder)
        }
        .accessibilityHidden(true)
    }

    @Environment(\.dynamicTypeSize) private var typeSize

    private var entrySections: some View {
        ForEach(viewModel.sections(including: pendingDrafts.compactMap(\.savedEntry))) { section in
            SectionHeader(title: section.title)
                .padding(.top, Spacing.s)

            let minimum: CGFloat = typeSize.isAccessibilitySize ? 600 : 290
            LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum), spacing: Spacing.cardGap, alignment: .top)],
                      spacing: Spacing.cardGap) {
                ForEach(section.entries) { entry in
                    if let draft = pendingDrafts.first(where: { $0.draftId == entry.id }) {
                        LocalSavedEntryRow(draft: draft, store: localDrafts, showsTime: true)
                    } else {
                        NavigationLink(value: JournalDetailRoute(entryId: entry.id)) {
                            EntryRow(entry: entry, showsTime: true, media: media)
                        }
                        .buttonStyle(.plain)
                        .onAppear {
                            guard isActiveTab else { return }
                            Task { await viewModel.loadNextPageIfNeeded(after: entry) }
                        }
                    }
                }
            }
        }
    }

    /// Bottom loading indicator while the next page is fetched.
    private var paginationFooter: some View {
        HStack {
            Spacer()
            ProgressView()
                .tint(Color.accentWarm)
            Spacer()
        }
        .padding(.vertical, Spacing.m)
    }

    private func filterTint(_ filter: JournalListViewModel.TypeFilter) -> Color {
        switch filter {
        case .all: return .accentWarm
        case .type(let type): return type.tint
        case .withPrompt: return .accentText
        }
    }

    // MARK: - Filter chips

    private var filterChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Spacing.s) {
                ForEach(JournalListViewModel.TypeFilter.allFilters, id: \.self) { filter in
                    FilterChip(
                        title: filter.title,
                        tint: filterTint(filter),
                        isSelected: viewModel.filter == filter,
                        action: { Task { await viewModel.selectFilter(filter) } }
                    )
                }
            }
            .padding(.vertical, Spacing.xs)
        }
        .scrollClipDisabled()
    }
}

// MARK: - Previews

#Preview("Light") {
    JournalListPreview()
}

#Preview("Dark") {
    JournalListPreview()
        .preferredColorScheme(.dark)
}

#Preview("Empty") {
    JournalListPreview(entries: [])
}

private struct JournalListPreview: View {
    var entries: [JournalEntry] = MockData.journalEntries

    var body: some View {
        JournalListView(
            journals: MockJournalRepository(entries: entries),
            profiles: MockProfileRepository(),
            ai: MockAIService(),
            media: MockMediaUploader(),
            onPrompt: { _ in }
        )
    }
}
