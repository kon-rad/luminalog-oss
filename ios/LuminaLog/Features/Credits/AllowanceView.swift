import SwiftUI

/// Menu > AI credits: how much of the month's allowance is left, when it
/// resets, what used it, and the switch for automatic processing.
struct AllowanceView: View {

    @Environment(\.scenePhase) private var phase
    @ObservedObject var service: AllowanceService
    @StateObject private var viewModel: AllowanceViewModel

    init(service: AllowanceService) {
        self.service = service
        _viewModel = StateObject(wrappedValue: AllowanceViewModel(service: service))
    }

    var body: some View {
        ThemedScroll {
            if let allowance = service.allowance, viewModel.measuredPeriod == nil {
                meterSection(allowance)
                if let message = allowance.guidance {
                    Text(message)
                        .font(.uiBody)
                        .foregroundStyle(Color.textSecondary)
                }
                splitSection(allowance)
                usageSection
                AICreditPacks(service: service)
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
            } else if let period = viewModel.measuredPeriod {
                ThemedSection(header: "This month · UTC",
                              footer: "Usage is measured in AI credits. No credits are deducted from your balance.") {
                    ThemedRow {
                        Text("\(AllowanceFormat.balance(period.total)) credits used")
                            .font(.statValue)
                            .foregroundStyle(Color.textPrimary)
                    }
                    ThemedDivider()
                    ThemedRow {
                        splitRow(title: "You asked", detail: "Requests you started", credits: period.manual)
                    }
                    ThemedDivider()
                    ThemedRow {
                        splitRow(title: "Automatic", detail: "Background processing", credits: period.automatic)
                    }
                }
                usageSection
            } else if viewModel.usageState == .idle || viewModel.usageState == .loading {
                ProgressView("Loading usage").frame(maxWidth: .infinity, minHeight: 120)
            } else {
                ThemedSection {
                    ThemedRow {
                        VStack(spacing: Spacing.s) {
                            Text("Couldn’t refresh AI usage. This doesn’t mean you’re out of credits.")
                            Button("Refresh usage") { Task { await viewModel.load() } }
                                .frame(minHeight: 44)
                        }
                            .frame(maxWidth: .infinity)
                            .font(.uiBody)
                            .foregroundStyle(Color.textSecondary)
                    }
                }
                if viewModel.usageState == .loaded { usageSection }
            }
            // Clear the persistent bottom navigation.
            Color.clear.frame(height: AppTabBar.scrollBottomPadding)
        }
        .navigationTitle("AI credits and usage")
        .navigationBarTitleDisplayMode(.inline)
        .task { await viewModel.load() }
        .onChange(of: phase) { _, newPhase in
            if newPhase == .active { Task { await viewModel.load() } }
        }
        .refreshable { await viewModel.load() }
    }

    // MARK: - Meter

    private func meterSection(_ allowance: Allowance) -> some View {
        ThemedSection(header: "\(allowance.tier.displayName) plan") {
            ThemedRow {
                VStack(alignment: .leading, spacing: Spacing.s) {
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        Text(allowance.balanceTitle)
                            .font(.uiBody)
                        Text(allowance.balanceText)
                            .font(.statValue)
                            .foregroundStyle(Color.textPrimary)
                        Text("Includes \(AllowanceFormat.balance(allowance.purchasedCredits)) purchased credits")
                            .font(.uiBody)
                            .foregroundStyle(Color.textSecondary)
                    }
                    if allowance.allowanceCredits > 0 {
                        Text("Monthly allowance used · \(AllowanceFormat.preciseCredits(allowance.usedCredits)) of \(AllowanceFormat.credits(allowance.allowanceCredits))")
                            .font(.captionText)
                        AllowanceMeterBar(usedFraction: allowance.usedFraction)
                    }
                    if let resetsAt = allowance.resetsAt {
                        Text("Monthly credits reset on \(AllowanceFormat.day(resetsAt))")
                            .font(.captionText)
                            .foregroundStyle(Color.textSecondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .combine)

        }
    }

    // MARK: - Split

    private func splitSection(_ allowance: Allowance) -> some View {
        ThemedSection(
            header: "Used this period · \(AllowanceFormat.balance(allowance.totalUsedCredits)) credits",
            footer: "\(AllowanceFormat.credits(allowance.backgroundReserveCredits)) credits are always kept for what you ask for. Automatic processing stops before it reaches them."
        ) {
            ThemedRow {
                splitRow(title: "You asked", detail: "Chats, calls and anything you tap",
                         credits: allowance.userUsedCredits + allowance.purchasedUsedCredits)
            }
            if allowance.purchasedUsedCredits > 0 {
                ThemedRow {
                    splitRow(title: "From purchased credits", detail: "Included in You asked",
                             credits: allowance.purchasedUsedCredits)
                }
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
            Text(AllowanceFormat.balance(credits))
                .font(.uiBody.weight(.semibold))
                .foregroundStyle(Color.textPrimary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title), \(AllowanceFormat.balance(credits)) credits")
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
                footer: "Each row shows one AI call. One action can make several calls. Amounts are in credits."
            ) {
                switch viewModel.usageState {
                case .idle, .loading:
                    ThemedRow {
                        HStack(spacing: Spacing.s) {
                            ProgressView()
                            Text("Loading").font(.uiBody).foregroundStyle(Color.textSecondary)
                        }.frame(maxWidth: .infinity)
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
                if let model = item.model, !model.isEmpty {
                    Text(model).font(.captionText).foregroundStyle(Color.textSecondary)
                }
                Text(AllowanceViewModel.featureTitle(item.feature))
                    .font(.uiBody)
                    .foregroundStyle(Color.textPrimary)
                Text("\(item.isAutomatic ? "Automatic" : "You asked"), \(AllowanceFormat.dayAndTime(item.at))")
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)
            }
            Spacer(minLength: Spacing.s)
            Text(AllowanceFormat.balance(item.credits))
                .font(.uiBody.weight(.semibold))
                .foregroundStyle(Color.textPrimary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(item.model ?? ""), \(AllowanceViewModel.featureTitle(item.feature)), \(item.isAutomatic ? "automatic" : "you asked"), "
                + "\(AllowanceFormat.balance(item.credits)) credits, \(AllowanceFormat.dayAndTime(item.at))"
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

#Preview("Max") {
    NavigationStack { AllowanceView(service: .preview(allowance: .sample(tier: .proPlus, used: 5_400, userUsed: 5_000))) }
}

#Preview("Used up, dark") {
    NavigationStack { AllowanceView(service: .preview(allowance: .sample(used: 2_000, userUsed: 1_700))) }
        .preferredColorScheme(.dark)
}

import RevenueCat
import FirebaseAuth

struct AICreditPacks: View {
    @ObservedObject var service: AllowanceService
    @State private var products: [StoreProduct] = []
    @State private var purchasing = false
    @State private var notice: String?
    private let packs = ["com.luminalog.ai.300": 300, "com.luminalog.ai.1000": 1000]

    var body: some View {
        VStack {
            if !products.isEmpty {
                ThemedSection(header: "Add AI credits", footer: "One-time purchase. Purchased credits never expire. Only manual requests use them, after monthly credits.") {
                    ForEach(products, id: \.productIdentifier) { product in
                        ThemedRow {
                            Button {
                                purchasing = true
                                Task { await buy(product) }
                            } label: {
                                HStack {
                                    Text("\(packs[product.productIdentifier] ?? 0) credits")
                                    Spacer()
                                    Text(product.localizedPriceString)
                                }.frame(minHeight: 44)
                            }.disabled(purchasing)
                        }
                    }
                }
                if let notice { Text(notice).font(.captionText) }
            }
        }.task {
            guard Purchases.isConfigured else { return }
            products = await Purchases.shared.products(Array(packs.keys)).sorted { $0.price < $1.price }
        }
    }

    @MainActor private func buy(_ product: StoreProduct) async {
        defer { purchasing = false }
        guard let uid = Auth.auth().currentUser?.uid, Purchases.shared.appUserID == uid else {
            notice = "Sign in again to confirm your purchase account."
            return
        }
        notice = nil
        do {
            let result = try await Purchases.shared.purchase(product: product)
            guard !result.userCancelled else { return }
            notice = "Purchase received. Your balance updates after confirmation."
            for delay in [1, 3, 6] {
                try await Task.sleep(for: .seconds(delay))
                guard Auth.auth().currentUser?.uid == uid else { return }
                await service.refresh()
            }
        } catch {
            notice = "Purchase unconfirmed. Check your balance and App Store purchases before retrying."
        }
    }
}
