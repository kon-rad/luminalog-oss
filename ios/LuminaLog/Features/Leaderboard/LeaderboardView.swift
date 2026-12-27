import SwiftUI

/// Global leaderboard with two tabs (prompts, total words), reached from
/// the Settings screen. Reads precomputed stats via `GET /v1/leaderboards`.
struct LeaderboardView: View {

    @StateObject private var viewModel: LeaderboardViewModel

    init(service: LeaderboardService, currentUserId: String?) {
        _viewModel = StateObject(
            wrappedValue: LeaderboardViewModel(service: service, currentUserId: currentUserId)
        )
    }

    var body: some View {
        ScrollView {
            VStack(spacing: Spacing.cardGap) {
                SegmentedChoice(title: "Board", options: LeaderboardViewModel.Board.allCases.map { ($0, $0.title) }, selection: $viewModel.selected)
                .padding(.horizontal, Spacing.screenMargin)

                content
            }
            .padding(.vertical, Spacing.m)
        }
        .overlay {
            if case .loading = viewModel.state { ProgressView().allowsHitTesting(false) }
        }
        .background(Color.appBackground.ignoresSafeArea())
        .navigationTitle("Leaderboard")
        .navigationBarTitleDisplayMode(.inline)
        .task { await viewModel.load() }
    }

    @ViewBuilder
    private var content: some View {
        switch viewModel.state {
        case .loading:
            EmptyView()
        case .failed(let message):
            VStack(spacing: Spacing.cardGap) {
                Text("Couldn't load the leaderboard.")
                    .font(.uiBody)
                    .foregroundStyle(Color.textPrimary)
                Text(message)
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)
                    .multilineTextAlignment(.center)
                Button { Task { await viewModel.load() } } label: {
                    Text("Retry")
                        .font(.uiBody.weight(.semibold))
                        .foregroundStyle(Color.onAccent)
                        .padding(.horizontal, Spacing.l)
                        .frame(minHeight: 44)
                        .background(RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous).fill(Color.accentWarm))
                }
                .buttonStyle(.plain)
            }
            .padding(Spacing.l)
        case .loaded:
            if viewModel.entries.isEmpty {
                Text("No rankings yet.")
                    .font(.uiBody)
                    .foregroundStyle(Color.textSecondary)
                    .padding(.top, Spacing.xl)
            } else {
                LazyVStack(spacing: Spacing.s) {
                    ForEach(viewModel.entries) { entry in
                        LeaderboardRow(
                            entry: entry,
                            board: viewModel.selected,
                            isCurrentUser: viewModel.isCurrentUser(entry)
                        )
                    }
                }
                .padding(.horizontal, Spacing.screenMargin)
            }
        }
    }
}

/// A single rank row: rank · avatar · name · value.
private struct LeaderboardRow: View {
    let entry: LeaderboardEntry
    let board: LeaderboardViewModel.Board
    let isCurrentUser: Bool

    @ScaledMetric(relativeTo: .body) private var avatarSize: CGFloat = 34

    var body: some View {
        HStack(spacing: Spacing.s) {
            Text("\(entry.rank)")
                .font(.uiBody.weight(.semibold).monospacedDigit())
                .foregroundStyle(Color.textSecondary)
                .frame(minWidth: 28, alignment: .trailing)

            avatar
                .frame(width: avatarSize, height: avatarSize)
                .clipShape(Circle())

            Text(displayName)
                .font(.uiBody)
                .foregroundStyle(Color.textPrimary)
                .lineLimit(1)

            Spacer(minLength: Spacing.s)

            Text(valueText)
                .font(.uiBody.weight(.semibold).monospacedDigit())
                .foregroundStyle(Color.accentWarm)
        }
        .padding(.horizontal, Spacing.cardPaddingH)
        .padding(.vertical, Spacing.cardPaddingV)
        .frame(minHeight: 44)
        .background(
            RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous)
                .fill(isCurrentUser ? Color.accentWarm.opacity(0.14) : Color.cardBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous)
                .strokeBorder(isCurrentUser ? Color.accentWarm : Color.line, lineWidth: 1)
        )
    }

    private var displayName: String {
        entry.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Anonymous"
            : entry.displayName
    }

    private var valueText: String {
        switch board {
        case .words:
            return entry.value.formatted(.number.grouping(.automatic))
        case .prompts:
            return entry.value.formatted(.number.grouping(.automatic))
        }
    }

    @ViewBuilder
    private var avatar: some View {
        if let url = entry.photoURL {
            AsyncImage(url: url) { phase in
                if case .success(let image) = phase {
                    image.resizable().scaledToFill()
                } else {
                    avatarPlaceholder
                }
            }
        } else {
            avatarPlaceholder
        }
    }

    private var avatarPlaceholder: some View {
        ZStack {
            Circle().fill(Color.accentWarm.opacity(0.18))
            if initials.isEmpty {
                Image(systemName: "person.fill")
                    .font(.system(size: 16, weight: .light))
                    .foregroundStyle(Color.accentWarm)
            } else {
                Text(initials)
                    .font(.system(.subheadline, design: .serif).weight(.semibold))
                    .foregroundStyle(Color.accentWarm)
            }
        }
    }

    private var initials: String {
        entry.displayName
            .split(separator: " ")
            .prefix(2)
            .compactMap { $0.first.map(String.init) }
            .joined()
            .uppercased()
    }
}
