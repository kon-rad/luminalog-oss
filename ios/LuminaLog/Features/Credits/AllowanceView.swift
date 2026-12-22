import SwiftUI

/// Menu > AI credits: how much of the month's allowance is left, when it
/// resets, what used it, and the switch for automatic processing.
///
/// Reached only while `AllowanceService.isVisible` is true. If the allowance
/// stops being available while the screen is open it says so in one line.
struct AllowanceView: View {

    @ObservedObject var service: AllowanceService
    @StateObject private var viewModel: AllowanceViewModel

    init(service: AllowanceService) {
        self.service = service
        _viewModel = StateObject(wrappedValue: AllowanceViewModel(service: service))
    }

    var body: some View {
        ThemedScroll {
            if let allowance = service.allowance {
                meterSection(allowance)
                splitSection(allowance)
                automaticSection
                if service.canOfferProPlus {
                    ProPlusOfferCard(
                        credits: service.allowanceCredits(for: .proPlus),
                        products: service.proPlusProducts,
                        purchasingProductId: viewModel.purchasingProductId,
                        onPurchase: { product in Task { await viewModel.purchase(product) } }
                    )
                    if let error = viewModel.purchaseError {
                        Text(error)
                            .font(.captionText)
                            .foregroundStyle(Color.danger)
                            .padding(.horizontal, Spacing.xs)
                    }
                } else {
                    Text(PlanCopy.rulesParagraph)
                        .font(.captionText)
                        .foregroundStyle(Color.textTertiary)
                        .padding(.horizontal, Spacing.xs)
                }
                usageSection
            } else {
                ThemedSection {
                    ThemedRow {
                        Text("AI credits are not available right now.")
                            .font(.uiBody)
                            .foregroundStyle(Color.textSecondary)
                    }
                }
            }
            // Clear the persistent bottom navigation.
            Color.clear.frame(height: AppTabBar.scrollBottomPadding)
        }
        .navigationTitle("AI credits")
        .navigationBarTitleDisplayMode(.inline)
        .task { await viewModel.load() }
        .refreshable { await viewModel.load() }
    }

    // MARK: - Meter

    private func meterSection(_ allowance: Allowance) -> some View {
        ThemedSection(header: "\(allowance.tier.displayName) plan") {
            ThemedRow {
                VStack(alignment: .leading, spacing: Spacing.s) {
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                        Text(AllowanceFormat.credits(allowance.remainingCredits))
                            .font(.statValue)
                            .foregroundStyle(Color.textPrimary)
                        Text("of \(AllowanceFormat.credits(allowance.allowanceCredits)) credits left")
                            .font(.uiBody)
                            .foregroundStyle(Color.textSecondary)
                    }
                    AllowanceMeterBar(usedFraction: allowance.usedFraction)
                    if let resetsAt = allowance.resetsAt {
                        Text("Resets on \(AllowanceFormat.day(resetsAt))")
                            .font(.captionText)
                            .foregroundStyle(Color.textSecondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Self.meterAccessibilityLabel(allowance))
        }
    }

    static func meterAccessibilityLabel(_ allowance: Allowance) -> String {
        var label = "\(AllowanceFormat.credits(allowance.remainingCredits)) of "
            + "\(AllowanceFormat.credits(allowance.allowanceCredits)) AI credits left"
        if let resetsAt = allowance.resetsAt {
            label += ", resets on \(AllowanceFormat.day(resetsAt))"
        }
        return label
    }

    // MARK: - Split

    private func splitSection(_ allowance: Allowance) -> some View {
        ThemedSection(
            header: "Used this month",
            footer: "\(AllowanceFormat.credits(allowance.backgroundReserveCredits)) credits are always kept for what you ask for. Automatic processing stops before it reaches them."
        ) {
            ThemedRow {
                splitRow(title: "You asked", detail: "Chats, calls and anything you tap",
                         credits: allowance.userUsedCredits)
            }
            ThemedDivider()
            ThemedRow {
                splitRow(title: "Automatic", detail: "Summaries, maps, memory and daily content",
                         credits: allowance.backgroundUsedCredits)
            }
        }
    }

    private func splitRow(title: String, detail: String, credits: Double) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.m) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.uiBody).foregroundStyle(Color.textPrimary)
                Text(detail).font(.captionText).foregroundStyle(Color.textSecondary)
            }
            Spacer(minLength: Spacing.s)
            Text(AllowanceFormat.credits(credits))
                .font(.uiBody.weight(.semibold))
                .foregroundStyle(Color.textPrimary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title), \(AllowanceFormat.credits(credits)) credits")
    }

    // MARK: - Automatic processing

    private var automaticSection: some View {
        ThemedSection(
            footer: "When this is off, Argo stops writing summaries, maps, memory and daily content by itself, so they use no credits. You can still ask for each one. New entries are still indexed for search."
        ) {
            ThemedRow {
                Toggle("Automatic processing", isOn: $service.automaticProcessingEnabled)
                    .font(.uiBody)
                    .foregroundStyle(Color.textPrimary)
                    .tint(Color.accentWarm)
            }
        }
    }

    // MARK: - Usage

    private var usageSection: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Spacing.s) {
                    ForEach(AllowanceViewModel.UsageFilter.allCases) { filter in
                        FilterChip(title: filter.title, isSelected: viewModel.filter == filter) {
                            viewModel.filter = filter
                        }
                        // The chip draws at 32 pt; the row gives it a 44 pt target.
                        .frame(minHeight: 44)
                    }
                }
            }

            ThemedSection(
                header: "Recent use",
                footer: "Only the feature, the time and the credits are recorded here. Never what you wrote or what Argo answered."
            ) {
                switch viewModel.usageState {
                case .idle, .loading:
                    ThemedRow {
                        HStack(spacing: Spacing.s) {
                            ProgressView()
                            Text("Loading").font(.uiBody).foregroundStyle(Color.textSecondary)
                        }
                    }
                case .failed:
                    ThemedRow {
                        Button { Task { await viewModel.loadUsage() } } label: {
                            Text("The list could not be loaded. Try again")
                                .font(.uiBody)
                                .foregroundStyle(Color.accentText)
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                    }
                case .loaded:
                    if viewModel.visibleItems.isEmpty {
                        ThemedRow {
                            Text("Nothing here yet.").font(.uiBody).foregroundStyle(Color.textSecondary)
                        }
                    } else {
                        ForEach(Array(viewModel.visibleItems.enumerated()), id: \.element.id) { index, item in
                            if index > 0 { ThemedDivider() }
                            ThemedRow { usageRow(item) }
                        }
                    }
                    if viewModel.canLoadMore {
                        ThemedDivider()
                        ThemedRow {
                            Button { Task { await viewModel.loadMore() } } label: {
                                HStack(spacing: Spacing.s) {
                                    if viewModel.isLoadingMore { ProgressView() }
                                    Text("Show earlier")
                                }
                                .font(.uiBody.weight(.semibold))
                                .foregroundStyle(Color.accentText)
                                .frame(maxWidth: .infinity, minHeight: 44)
                            }
                            .buttonStyle(.plain)
                            .disabled(viewModel.isLoadingMore)
                        }
                    }
                }
            }
        }
    }

    private func usageRow(_ item: AllowanceUsageItem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.m) {
            VStack(alignment: .leading, spacing: 2) {
                Text(AllowanceViewModel.featureTitle(item.feature))
                    .font(.uiBody)
                    .foregroundStyle(Color.textPrimary)
                Text("\(item.isAutomatic ? "Automatic" : "You asked"), \(AllowanceFormat.dayAndTime(item.at))")
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)
            }
            Spacer(minLength: Spacing.s)
            Text(AllowanceFormat.preciseCredits(item.credits))
                .font(.uiBody.weight(.semibold))
                .foregroundStyle(Color.textPrimary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(AllowanceViewModel.featureTitle(item.feature)), \(item.isAutomatic ? "automatic" : "you asked"), "
                + "\(AllowanceFormat.preciseCredits(item.credits)) credits, \(AllowanceFormat.dayAndTime(item.at))"
        )
    }
}

/// The allowance bar: the used share in the accent colour over a hairline track.
struct AllowanceMeterBar: View {

    /// 0...1.
    let usedFraction: Double

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous)
                    .fill(Color.line)
                RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous)
                    .fill(usedFraction >= 1 ? Color.danger : Color.accentWarm)
                    .frame(width: proxy.size.width * min(1, max(0, usedFraction)))
            }
        }
        .frame(height: 8)
        .accessibilityHidden(true)
    }
}

#Preview("Pro, part used") {
    NavigationStack { AllowanceView(service: .preview()) }
}

#Preview("Pro Plus") {
    NavigationStack { AllowanceView(service: .preview(allowance: .sample(tier: .proPlus, used: 5_400, userUsed: 5_000))) }
}

#Preview("Used up, dark") {
    NavigationStack { AllowanceView(service: .preview(allowance: .sample(used: 2_000, userUsed: 1_700))) }
        .preferredColorScheme(.dark)
}
