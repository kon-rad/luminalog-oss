import SwiftUI

/// Draft plan copy for the allowance screens and the paywall, kept in one place
/// for review before release.
///
/// Prices are never written here: every price on screen is the text StoreKit
/// returned. Credit amounts come from the server catalog when it is loaded.
enum PlanCopy {

    static func proAllowance(_ credits: Double) -> String {
        "Pro includes \(AllowanceFormat.credits(credits)) AI credits a month."
    }

    static func proPlusAllowance(_ credits: Double) -> String {
        "Max includes \(AllowanceFormat.credits(credits)) AI credits a month."
    }

    static func comparison(pro: Double, max: Double) -> String {
        "Monthly plans · Pro \(AllowanceFormat.credits(pro)) / Max \(AllowanceFormat.credits(max)) AI credits"
    }

    /// The three rules every plan surface states plainly.
    static let rules: [String] = [
        "Automatic processing uses monthly credits too.",
        "Unused monthly credits reset each billing cycle. Purchased credits never expire.",
        "Only requests you start can use purchased credits. On-device AI and your own provider key use no credits."
    ]

    static let rulesParagraph = rules.joined(separator: " ")
}

/// The Max purchase option: what it includes and one button per product
/// the store returned. The caller shows it only when there is a product.
struct ProPlusOfferCard: View {

    let credits: Double
    let products: [SubscriptionProduct]
    /// Id of the product being bought, or nil.
    let purchasingProductId: String?
    let onPurchase: (SubscriptionProduct) -> Void

    var body: some View {
        ThemedSection(header: "Max", footer: PlanCopy.rulesParagraph) {
            ThemedRow {
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text(PlanCopy.proPlusAllowance(credits))
                        .font(.uiBody.weight(.semibold))
                        .foregroundStyle(Color.textPrimary)
                    Text("Everything in Pro, with a larger monthly allowance for chats, calls and reflections.")
                        .font(.captionText)
                        .foregroundStyle(Color.textSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach(products) { product in
                ThemedDivider()
                ThemedRow { purchaseButton(product) }
            }
        }
    }

    private func purchaseButton(_ product: SubscriptionProduct) -> some View {
        let isBuying = purchasingProductId == product.id
        return Button { onPurchase(product) } label: {
            HStack(spacing: Spacing.s) {
                if isBuying { ProgressView().tint(Color.onAccent) }
                Text("Get Max, \(product.priceLabel)")
                    .multilineTextAlignment(.center)
            }
            .font(.uiBody.weight(.semibold))
            .foregroundStyle(Color.onAccent)
            .padding(.horizontal, Spacing.m)
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(
                RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous)
                    .fill(Color.accentWarm.opacity(purchasingProductId == nil ? 1 : 0.6))
            )
        }
        .buttonStyle(.plain)
        .disabled(purchasingProductId != nil)
        .accessibilityLabel("Get Max, \(product.priceLabel)")
    }
}

/// Paywall companion sheet: what each plan's AI credits are, and the Max
/// purchase when the store returned it. Opened from the "AI credits and Pro
/// Plus" link under the hosted paywall, which keeps showing the Pro prices.
struct PlansAndCreditsView: View {

    @ObservedObject var service: AllowanceService
    @StateObject private var viewModel: AllowanceViewModel
    @Environment(\.dismiss) private var dismiss

    init(service: AllowanceService) {
        self.service = service
        _viewModel = StateObject(wrappedValue: AllowanceViewModel(service: service))
    }

    var body: some View {
        NavigationStack {
            ThemedScroll {
                ThemedSection(header: "Pro") {
                    ThemedRow {
                        Text(PlanCopy.proAllowance(service.allowanceCredits(for: .pro)))
                            .font(.uiBody)
                            .foregroundStyle(Color.textPrimary)
                    }
                }

                if service.canOfferProPlus {
                    ProPlusOfferCard(
                        credits: service.allowanceCredits(for: .proPlus),
                        products: service.proPlusProducts,
                        purchasingProductId: viewModel.purchasingProductId,
                        onPurchase: { product in
                            Task {
                                await viewModel.purchase(product)
                                if viewModel.purchaseError == nil { dismiss() }
                            }
                        }
                    )
                } else {
                    Text(PlanCopy.rulesParagraph)
                        .font(.captionText)
                        .foregroundStyle(Color.textTertiary)
                        .padding(.horizontal, Spacing.xs)
                }

                if let error = viewModel.purchaseError {
                    Text(error)
                        .font(.captionText)
                        .foregroundStyle(Color.danger)
                        .padding(.horizontal, Spacing.xs)
                }

                PaywallLegalFooter()
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            .navigationTitle("Go deeper with Argo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }.foregroundStyle(Color.accentWarm)
                }
            }
        }
        .task {
            await service.refresh()
            await service.loadProducts()
        }
    }
}

#Preview("Plans, Max available") {
    PlansAndCreditsView(service: .preview())
}

#Preview("Plans, no Max product") {
    PlansAndCreditsView(service: .preview(proPlusProducts: []))
}
