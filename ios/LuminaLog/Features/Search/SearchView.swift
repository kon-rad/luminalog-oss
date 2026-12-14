import SwiftUI

/// Full-screen search overlay with one Search field.
/// Presented via `.fullScreenCover` from `JournalListView`.
struct SearchView: View {

    @Environment(\.dismiss) private var dismiss
    @StateObject private var viewModel: SearchViewModel

    private let journals: JournalRepository
    private let profiles: ProfileRepository
    private let ai: AIService
    private let media: MediaUploader
    private let onPrompt: (CreateEntryRequest) -> Void
    private let onRetryProcessing: ((String) -> Void)?
    /// Runs one search on appear. Used by screenshots and previews.
    private let initialQuery: String?

    init(
        ai: AIService,
        journals: JournalRepository,
        profiles: ProfileRepository,
        media: MediaUploader,
        onPrompt: @escaping (CreateEntryRequest) -> Void,
        onRetryProcessing: ((String) -> Void)? = nil,
        initialQuery: String? = nil
    ) {
        _viewModel = StateObject(wrappedValue: SearchViewModel(ai: ai))
        self.initialQuery = initialQuery
        self.ai = ai
        self.journals = journals
        self.profiles = profiles
        self.media = media
        self.onPrompt = onPrompt
        self.onRetryProcessing = onRetryProcessing
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                searchBar
                Rectangle().fill(Color.line).frame(height: 1)
                resultBody
            }
            .background(Color.appBackground.ignoresSafeArea())
            .ignoresSafeArea(.keyboard)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.body.weight(.medium))
                    }
                    .accessibilityLabel("Close search")
                }
            }
            .onAppear { viewModel.discardResultsIfAccountChanged() }
            .task {
                guard let initialQuery, viewModel.query.isEmpty else { return }
                viewModel.query = initialQuery
                await viewModel.search()
            }
            .navigationDestination(for: JournalDetailRoute.self) { route in
                JournalDetailView(
                    entryId: route.entryId,
                    journals: journals,
                    profiles: profiles,
                    ai: ai,
                    media: media,
                    onPrompt: onPrompt,
                    onRetryProcessing: onRetryProcessing
                )
            }
        }
    }

    // MARK: - Search bar

    private var searchBar: some View {
        HStack(spacing: Spacing.s) {
            ThemedSearchField(placeholder: "Search your journal", text: $viewModel.query)
                .submitLabel(.search)
                .onSubmit { Task { await viewModel.search() } }

            Button {
                Task { await viewModel.search() }
            } label: {
                Text("Search")
                    .font(.uiBody.weight(.semibold))
                    .foregroundStyle(Color.accentText)
                    .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            .disabled(!viewModel.canSearch)
        }
        .padding(.horizontal, Spacing.m)
        .padding(.top, Spacing.m)
        .padding(.bottom, Spacing.s)
    }

    // MARK: - Result body

    @ViewBuilder
    private var resultBody: some View {
        switch viewModel.state {
        case .idle:
            Spacer()
        case .loading:
            Spacer()
            ProgressView()
                .tint(Color.accentWarm)
            Spacer()
        case .results(_, let mayBeIncomplete):
            resultsList(mayBeIncomplete: mayBeIncomplete)
        case .empty(let mayBeIncomplete):
            Spacer()
            EmptyStateView(
                systemImage: "magnifyingglass",
                title: "No results",
                message: mayBeIncomplete
                    ? "Nothing matched yet. Your journal is still being prepared for search, so some results may be missing."
                    : "Nothing in your journal matched. Search finds related passages, so a name or exact phrase can be missed. Try describing it another way."
            )
            Spacer()
        case .unavailable:
            Spacer()
            EmptyStateView(
                systemImage: "wifi.exclamationmark",
                title: "Search unavailable",
                message: "Search could not be reached. Check your connection and try again. You can still browse your journal.",
                actionTitle: "Retry",
                action: { Task { await viewModel.search() } }
            )
            Spacer()
        case .restricted(let restriction):
            Spacer()
            EmptyStateView(
                systemImage: "lock",
                title: restrictionTitle(restriction),
                message: restrictionMessage(restriction)
            )
            Spacer()
        }
    }

    private func restrictionTitle(_ restriction: SearchViewModel.Restriction) -> String {
        switch restriction {
        case .consent: return "Search is off"
        case .plan: return "Search is part of Pro"
        case .access: return "Search is not available"
        }
    }

    private func restrictionMessage(_ restriction: SearchViewModel.Restriction) -> String {
        switch restriction {
        case .consent:
            return "Search sends your query and journal passages for hosted processing, which needs AI data sharing. It is off for this account, so nothing was sent. Search stays off until you agree to AI data sharing."
        case .plan:
            return "Your current plan does not include search. You can still browse your journal by date and type."
        case .access:
            return "Search is not available for this account right now. You can still browse your journal by date and type."
        }
    }

    private func resultsList(mayBeIncomplete: Bool) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if viewModel.availableTypes.count > 1 {
                    typeChips
                }
                if mayBeIncomplete {
                    incompleteNote
                }
                ForEach(viewModel.visibleResults) { result in
                    NavigationLink(value: JournalDetailRoute(entryId: result.journalId)) {
                        SearchResultRow(result: result)
                    }
                    .buttonStyle(.plain)
                    Rectangle().fill(Color.line).frame(height: 1)
                        .padding(.leading, Spacing.screenMargin)
                }
            }
            .padding(.bottom, AppTabBar.scrollBottomPadding)
        }
    }

    private var typeChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Spacing.s) {
                FilterChip(
                    title: "All",
                    isSelected: viewModel.typeFilter == nil,
                    action: { viewModel.typeFilter = nil }
                )
                ForEach(viewModel.availableTypes, id: \.self) { type in
                    FilterChip(
                        title: type.displayName,
                        tint: type.tint,
                        isSelected: viewModel.typeFilter == type,
                        action: { viewModel.typeFilter = type }
                    )
                }
            }
            .padding(.horizontal, Spacing.screenMargin)
            .padding(.vertical, Spacing.s)
        }
    }

    private var incompleteNote: some View {
        Label("Some results may be missing while your journal is prepared for search.", systemImage: "clock")
            .font(.captionText)
            .foregroundStyle(Color.textSecondary)
            .padding(.horizontal, Spacing.screenMargin)
            .padding(.vertical, Spacing.s)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("search-index-incomplete")
    }
}

// MARK: - Result row

private struct SearchResultRow: View {

    let result: SearchResult

    private var dateText: String {
        guard !result.date.isEmpty,
              let date = ISO8601DateFormatter().date(from: result.date + "T00:00:00Z")
        else { return result.date }
        return date.formatted(.dateTime.month(.abbreviated).day().year())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text(result.title.isEmpty ? "Untitled" : result.title)
                .font(.entryTitle)
                .foregroundStyle(Color.textPrimary)
                .lineLimit(1)

            Text(dateText)
                .font(.captionText)
                .foregroundStyle(Color.textSecondary)

            if !result.snippet.isEmpty {
                Text(result.snippet)
                    .font(.uiBody)
                    .foregroundStyle(Color.textSecondary)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, Spacing.screenMargin)
        .padding(.vertical, Spacing.cardPaddingV)
        .frame(minHeight: 44)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

// MARK: - Previews

#Preview("Results") {
    SearchView(
        ai: MockAIService(),
        journals: MockJournalRepository(entries: MockData.journalEntries),
        profiles: MockProfileRepository(),
        media: MockMediaUploader(),
        onPrompt: { _ in }
    )
}

#Preview("Dark") {
    SearchView(
        ai: MockAIService(),
        journals: MockJournalRepository(entries: MockData.journalEntries),
        profiles: MockProfileRepository(),
        media: MockMediaUploader(),
        onPrompt: { _ in }
    )
    .preferredColorScheme(.dark)
}
