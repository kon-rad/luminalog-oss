import SwiftUI

/// Full-screen Insights dashboard, presented from the Journal list. All
/// computation is on-device (ADR-0032).
struct InsightsView: View {

    @StateObject private var viewModel: InsightsViewModel
    @Environment(\.dismiss) private var dismiss

    init(journals: JournalRepository) {
        _viewModel = StateObject(wrappedValue: InsightsViewModel(journals: journals))
    }

    var body: some View {
        NavigationStack {
            content
                .background(Color.appBackground.ignoresSafeArea())
                .navigationTitle("Insights")
                .navigationBarTitleDisplayMode(.inline)
                #if os(iOS)
                .toolbarBackground(Color.appBackground, for: .navigationBar)
                #endif
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button("Done") { dismiss() }.foregroundStyle(Color.accentText)
                    }
                }
        }
        .presentationBackground(Color.appBackground)
        .presentationCornerRadius(CornerRadius.xLarge)
        .task { await viewModel.load() }
        .onAppear { Analytics.capture(.insightViewed) }
    }

    @ViewBuilder
    private var content: some View {
        switch viewModel.state {
        case .idle, .loading:
            ProgressView("Reading your journal…")
                .tint(Color.accentWarm)
                .foregroundStyle(Color.textSecondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .empty:
            EmptyStateView(
                systemImage: "chart.bar.xaxis",
                title: "No insights yet",
                message: "Write a few entries and your journal’s patterns will appear here."
            )
        case .failed:
            EmptyStateView(
                systemImage: "wifi.exclamationmark",
                title: "Couldn’t load your insights",
                message: "Something went wrong reading your journal. Check your connection and try again.",
                actionTitle: "Retry",
                action: { Task { await viewModel.retry() } }
            )
        case .loaded(let insights):
            ScrollView {
                VStack(spacing: Spacing.cardGap) {
                    if insights.showWords {
                        InsightsCard(title: "Your words", subtitle: "Most-used words across your journal") {
                            WordCloudView(words: insights.words)
                        }
                    }
                    if insights.showEmotionTrend {
                        InsightsCard(title: "Emotional trends", subtitle: "Dominant emotion by day") {
                            EmotionTrendChart(points: insights.emotionTrend)
                        }
                    }
                    if insights.showActivity {
                        InsightsCard(title: "Activity", subtitle: "Your journaling over the last few months") {
                            ActivityHeatmap(days: insights.activity)
                        }
                    }
                    if insights.showTypes {
                        InsightsCard(title: "How you journal", subtitle: "Entries by type") {
                            EntryTypeChart(slices: insights.types)
                        }
                    }
                }
                .padding(Spacing.screenMargin)
            }
        }
    }
}
