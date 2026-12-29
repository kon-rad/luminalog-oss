import SwiftUI

/// Shown when the server refuses something the person asked for because the
/// month's AI credits are used: when they reset, an upgrade when there is a
/// larger plan to buy, and the way to on-device models.
struct AllowanceUsedView: View {

    let refusal: AllowanceRefusal
    @ObservedObject var service: AllowanceService
    let auth: AuthService
    @StateObject private var viewModel: AllowanceViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var checking = false
    @State private var checked = false
    @State private var showPlans = false
    @State private var showCallVoice = false

    init(refusal: AllowanceRefusal, service: AllowanceService, auth: AuthService) {
        self.refusal = refusal
        self.service = service
        self.auth = auth
        _viewModel = StateObject(wrappedValue: AllowanceViewModel(service: service))
    }

    /// The upgrade is offered only when the server named a larger tier and the
    /// store returned its product.
    static func offersUpgrade(refusal: AllowanceRefusal, products: [SubscriptionProduct]) -> Bool {
        refusal.upgradeTier == .proPlus && !products.isEmpty
    }

    static func resetLine(for refusal: AllowanceRefusal) -> String {
        guard let resetsAt = refusal.resetsAt else {
            return "Check your balance again after any pending requests finish."
        }
        return "Your monthly credits reset on \(AllowanceFormat.day(resetsAt))."
    }

    var body: some View {
        NavigationStack {
            ThemedScroll {
                VStack(alignment: .leading, spacing: Spacing.s) {
                    Text("No AI credits available")
                        .font(.journalDetailTitle)
                        .foregroundStyle(Color.textPrimary)
                        .accessibilityAddTraits(.isHeader)
                    Text(Self.resetLine(for: refusal))
                        .font(.uiBody)
                        .foregroundStyle(Color.textSecondary)
                    Text("Your journal is not affected. You can keep writing, recording and reading everything you have.")
                        .font(.uiBody)
                        .foregroundStyle(Color.textSecondary)
                }
                .padding(.horizontal, Spacing.xs)
                .padding(.top, Spacing.s)

                Button(checking ? "Checking…" : "Check balance") {
                    checking = true
                    Task {
                        await service.refresh()
                        checking = false
                        checked = true
                        if (service.allowance?.remainingCredits ?? 0) > 0 { dismiss() }
                    }
                }
                .frame(minHeight: 44)
                .disabled(checking)
                if checked && !checking {
                    Text(service.allowance?.balanceText ?? "Balance unavailable. Try again when connected.")
                }
                if refusal.tier == .free {
                    Button("Compare Pro and Max") { showPlans = true }
                        .frame(minHeight: 44)
                        .sheet(isPresented: $showPlans, onDismiss: {
                            Task {
                                await service.refresh()
                                if (service.allowance?.remainingCredits ?? 0) > 0 { dismiss() }
                            }
                        }) { SubscriptionPaywall() }
                }
                AICreditPacks(service: service)
                if Self.offersUpgrade(refusal: refusal, products: service.proPlusProducts) {
                    ProPlusOfferCard(
                        credits: service.allowanceCredits(for: .proPlus),
                        products: service.proPlusProducts,
                        purchasingProductId: viewModel.purchasingProductId,
                        onPurchase: { product in
                            Task {
                                await viewModel.purchase(product)
                                if (service.allowance?.remainingCredits ?? 0) > 0 { dismiss() }
                            }
                        }
                    )
                    if let error = viewModel.purchaseError {
                        Text(error)
                            .font(.captionText)
                            .foregroundStyle(Color.danger)
                            .padding(.horizontal, Spacing.xs)
                    }
                }

                ThemedSection(
                    header: "Keep going without credits",
                    footer: "Speech and voices that run on this iPhone do not use credits."
                ) {
                    NavigationLink {
                        ArgoSpeechSettingsView(auth: auth)
                    } label: {
                        ThemedRow { linkLabel("On-device speech", detail: "Transcribe voice entries on this iPhone") }
                    }
                    .buttonStyle(.plain)
                    ThemedDivider()
                    // The voice screen brings its own navigation and Done button,
                    // so it is a sheet and not a pushed page.
                    Button { showCallVoice = true } label: {
                        ThemedRow { linkLabel("Call voice", detail: "Choose a voice that speaks on this iPhone") }
                    }
                    .buttonStyle(.plain)
                }

                if !Self.offersUpgrade(refusal: refusal, products: service.proPlusProducts) {
                    Text(PlanCopy.rulesParagraph)
                        .font(.captionText)
                        .foregroundStyle(Color.textTertiary)
                        .padding(.horizontal, Spacing.xs)
                }
            }
            .navigationTitle("AI credits")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }.foregroundStyle(Color.accentWarm)
                }
            }
        }
        .onChange(of: service.allowance?.remainingCredits) { _, balance in
            if let balance, balance > 0 { dismiss() }
        }
        .task { await service.loadProducts() }
        .sheet(isPresented: $showCallVoice) {
            CallVoiceSelectionView(inCall: false)
                .presentationCornerRadius(CornerRadius.xLarge)
                .presentationBackground(Color.appBackground)
        }
    }

    private func linkLabel(_ title: String, detail: String) -> some View {
        HStack(spacing: Spacing.m) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.uiBody).foregroundStyle(Color.textPrimary)
                Text(detail).font(.captionText).foregroundStyle(Color.textSecondary)
            }
            Spacer(minLength: Spacing.s)
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.textSecondary.opacity(0.6))
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title), \(detail)")
    }
}

/// Raises the screen for a refused call: the allowance screen for used credits,
/// the existing paywall for a missing subscription.
///
/// A sheet cannot present from under a full-screen cover, so the root view and
/// each cover carry this modifier and only the one on top is `isActive`.
private struct AllowancePromptModifier: ViewModifier {

    @ObservedObject var service: AllowanceService
    let auth: AuthService
    let isActive: Bool

    private var item: Binding<AllowancePrompt?> {
        Binding(
            get: { isActive ? service.prompt : nil },
            set: { if isActive { service.prompt = $0 } }
        )
    }

    func body(content: Content) -> some View {
        content.sheet(item: item) { prompt in
            Group {
                switch prompt {
                case .allowanceUsed(let refusal):
                    AllowanceUsedView(refusal: refusal, service: service, auth: auth)
                case .subscriptionRequired:
                    SubscriptionPaywall()
                }
            }
            .environment(\.allowanceService, service)
            .presentationCornerRadius(CornerRadius.xLarge)
            .presentationBackground(Color.appBackground)
        }
    }
}

extension View {
    /// Presents the allowance screen or the paywall when the server refuses a
    /// call the person asked for. `isActive` is false while a full-screen cover
    /// that carries its own copy of this modifier is on top.
    func allowancePrompts(_ service: AllowanceService, auth: AuthService, isActive: Bool = true) -> some View {
        modifier(AllowancePromptModifier(service: service, auth: auth, isActive: isActive))
    }
}

#Preview("Pro, upgrade offered") {
    AllowanceUsedView(
        refusal: AllowanceRefusal(reason: .allowanceExhausted, tier: .pro, remainingCredits: 0,
                                  resetsAtMs: 1_768_435_200_000, upgradeTier: .proPlus),
        service: .preview(allowance: .sample(used: 2_000)),
        auth: MockAuthService()
    )
}

#Preview("Max, no upgrade") {
    AllowanceUsedView(
        refusal: AllowanceRefusal(reason: .allowanceExhausted, tier: .proPlus, remainingCredits: 0,
                                  resetsAtMs: 1_768_435_200_000, upgradeTier: nil),
        service: .preview(allowance: .sample(tier: .proPlus, used: 6_000)),
        auth: MockAuthService()
    )
}
