import SwiftUI
import RevenueCat
import RevenueCatUI

/// Thin wrapper around RevenueCat's hosted `PaywallView`. Loads an offering by
/// identifier (nil = the current offering) and renders its dashboard-designed
/// paywall. When RevenueCat isn't configured (demo/preview builds) it shows a
/// graceful unavailable state instead of crashing on `Purchases.shared`.
struct HostedPaywall: View {

    /// Offering identifier to load, or nil for the current offering.
    let offeringIdentifier: String?
    let displayCloseButton: Bool
    /// Which surface raised this paywall, for the funnel. Defaults to
    /// `.settings` so existing call sites compile unchanged.
    var analyticsSource: AnalyticsEvent.PaywallSource = .settings
    var onPurchaseCompleted: ((CustomerInfo) -> Void)? = nil
    var onRestoreCompleted: ((CustomerInfo) -> Void)? = nil

    @State private var offering: Offering?
    @State private var loadFailed = false
    @State private var debugMessage: String = ""

    var body: some View {
        Group {
            if !Purchases.isConfigured || loadFailed {
                unavailable
            } else if let offering {
                RevenueCatUI.PaywallView(offering: offering, displayCloseButton: displayCloseButton)
                    // RevenueCat owns the purchase button, so this modifier is
                    // the only place the intent to buy is observable. The
                    // product id is the sole property; nothing else here is
                    // ours to report.
                    .onPurchaseStarted { package in
                        Analytics.capture(.purchaseStarted(productId: package.storeProduct.productIdentifier))
                    }
                    .onPurchaseCompleted { info in onPurchaseCompleted?(info) }
                    .onRestoreCompleted { info in onRestoreCompleted?(info) }
            } else {
                ZStack {
                    Color.appBackground.ignoresSafeArea()
                    ProgressView().tint(Color.accentWarm)
                }
            }
        }
        .task { await load() }
        .onAppear { Analytics.capture(.paywallShown(source: analyticsSource)) }
        .onDisappear { Analytics.capture(.paywallDismissed(source: analyticsSource)) }
    }

    private var unavailable: some View {
        ZStack {
            Color.appBackground.ignoresSafeArea()
            VStack(spacing: 8) {
                Text("Plans aren't available right now.")
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)
                #if DEBUG
                Text(debugMessage)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(Color.textSecondary.opacity(0.6))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, Spacing.l)
                #endif
            }
        }
    }

    private func load() async {
        guard Purchases.isConfigured, offering == nil else {
            debugMessage = "Purchases.isConfigured=\(Purchases.isConfigured)"
            return
        }
        do {
            let offerings = try await Purchases.shared.offerings()
            let allKeys = offerings.all.keys.joined(separator: ", ")
            if let id = offeringIdentifier {
                offering = offerings.offering(identifier: id) ?? offerings.all[id]
                if id == "journal_v2", let candidate = offering {
                    let ids = Set(candidate.availablePackages.map { $0.storeProduct.productIdentifier })
                    let expected: Set<String> = ["com.luminalog.pro.monthly.v2", ProPlusCatalog.monthlyProductId]
                    if ids != expected { offering = nil }
                }
                if offering == nil {
                    debugMessage = "offering '\(id)' not found. Available: [\(allKeys)]"
                    loadFailed = true
                }
            } else {
                offering = offerings.current
                if offering == nil {
                    debugMessage = "current offering is nil. Available: [\(allKeys)]"
                    loadFailed = true
                }
            }
        } catch {
            debugMessage = "offerings() threw: \(error)"
            loadFailed = true
        }
    }
}

/// Optional monthly plans. Entry and journal recovery are independent of purchases.
struct SubscriptionPaywall: View {

    @Environment(\.dismiss) private var dismiss
    /// Nil in previews and screenshot mode, where the plans link is not shown.
    @Environment(\.allowanceService) private var allowance
    @State private var showPlans = false

    private let isDismissible: Bool
    private let onSignOut: (() -> Void)?

    init(isDismissible: Bool = true, onSignOut: (() -> Void)? = nil) {
        self.isDismissible = isDismissible
        self.onSignOut = onSignOut
    }

    var body: some View {
        HostedPaywall(
            offeringIdentifier: "journal_v2",
            displayCloseButton: isDismissible,
            onPurchaseCompleted: { _ in if isDismissible { dismiss() } },
            onRestoreCompleted: { info in
                if isDismissible, info.entitlements[SubscriptionGate.proEntitlementId]?.isActive == true {
                    dismiss()
                }
            }
        )
        .overlay(alignment: .bottom) {
            VStack(spacing: Spacing.s) {
                if let allowance {
                    PlansLink(service: allowance) { showPlans = true }
                }
                if !isDismissible, let onSignOut {
                    Button { onSignOut() } label: {
                        Text("Sign out")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Sign out")
                } else {
                    // Dismissible sheet: the hosted paywall already renders the
                    // required Terms/Privacy links, so show the native legal
                    // footer only where the hosted template's footer isn't relied on.
                    PaywallLegalFooter()
                }
            }
            .padding(.bottom, Spacing.xs)
        }
        .sheet(isPresented: $showPlans) {
            if let allowance {
                PlansAndCreditsView(service: allowance)
                    .presentationCornerRadius(CornerRadius.xLarge)
                    .presentationBackground(Color.appBackground)
            }
        }
        .task { await allowance?.loadProducts() }
    }
}

/// The link under the hosted paywall to the native plans sheet: what the AI
/// credits of each plan are, and the Max purchase. It names Max only
/// when the store returned the product.
private struct PlansLink: View {

    @ObservedObject var service: AllowanceService
    let action: () -> Void

    static func title(offersProPlus: Bool) -> String {
        offersProPlus ? "AI credits and Max" : "About AI credits"
    }

    var body: some View {
        Button(action: action) {
            Text(Self.title(offersProPlus: service.canOfferProPlus))
                .font(.subheadline.weight(.semibold))
                .underline()
                .foregroundStyle(Color.textPrimary)
                .padding(.horizontal, Spacing.m)
                .frame(minHeight: 44)
                .background(
                    RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous)
                        .fill(Color.cardBackground)
                )
        }
        .buttonStyle(.plain)
        .accessibilityHint("Shows what each plan includes")
    }
}

/// Terms of Use + Privacy Policy links, rendered natively at the bottom of every
/// subscription paywall (App Store Guideline 3.1.2(c)). Kept in-app, rather than
/// relying solely on the RevenueCat hosted-paywall template's footer config, so
/// the required legal links are always present and verifiable in the binary.
struct PaywallLegalFooter: View {
    @Environment(\.openURL) private var openURL

    var body: some View {
        HStack(spacing: Spacing.s) {
            link("Terms of Use", "https://myargoquest.com/terms")
            Text("·").foregroundStyle(Color.textSecondary.opacity(0.5))
            link("Privacy Policy", "https://myargoquest.com/privacy")
        }
        .font(.caption2)
        .padding(.vertical, Spacing.xs)
        .padding(.horizontal, Spacing.m)
        .background(RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous).fill(Color.cardBackground))
    }

    private func link(_ title: String, _ urlString: String) -> some View {
        Button {
            if let url = URL(string: urlString) { openURL(url) }
        } label: {
            Text(title)
                .underline()
                .foregroundStyle(Color.textSecondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityHint("Opens in Safari")
    }
}

/// Namespacing for the single Pro entitlement id, kept identical to
/// `RevenueCatSubscriptionService.proEntitlementId`.
enum SubscriptionGate {
    static let proEntitlementId = "pro"
}

#Preview("Gate (sign-out)") {
    SubscriptionPaywall(isDismissible: false, onSignOut: {})
}

#Preview("Dismissible") {
    Color.appBackground.sheet(isPresented: .constant(true)) {
        SubscriptionPaywall()
    }
}
