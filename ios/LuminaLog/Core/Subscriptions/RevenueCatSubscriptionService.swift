import Foundation
import RevenueCat

/// Errors specific to subscription purchases.
enum SubscriptionError: LocalizedError {
    case productNotFound(String)

    var errorDescription: String? {
        switch self {
        case .productNotFound(let id):
            return "Subscription product \(id) was not found."
        }
    }
}

/// `SubscriptionService` wrapping the RevenueCat Purchases SDK.
///
/// Only instantiated when a RevenueCat API key is present in Info.plist
/// (`REVENUECAT_API_KEY`); otherwise DI falls back to the mock.
@MainActor
final class RevenueCatSubscriptionService: SubscriptionService {

    /// The single entitlement defined in the spec (§2.5).
    static let proEntitlementId = "pro"

    init(apiKey: String, appUserId: String?) {
        if !Purchases.isConfigured {
            // appUserID = firebaseUid keeps RevenueCat/Firebase/proxy identities aligned.
            Purchases.configure(withAPIKey: apiKey, appUserID: appUserId)
        }
    }

    // MARK: - SubscriptionService

    func entitlementStream() -> AsyncStream<Entitlement> {
        AsyncStream { continuation in
            let task = Task {
                for await info in Purchases.shared.customerInfoStream {
                    continuation.yield(Self.entitlement(from: info))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Align the RevenueCat identity with the signed-in Firebase user.
    ///
    /// Honest caveat: configure-time `appUserID` only captures whoever was
    /// signed in at launch. The identity is truly aligned only once this is
    /// wired to auth-state changes (sign-in → `setUser(uid)`, sign-out →
    /// `setUser(nil)`), which happens in the auth task (Task 4).
    func setUser(_ uid: String?) async {
        guard Purchases.isConfigured else { return }
        do {
            if let uid {
                _ = try await Purchases.shared.logIn(uid)
            } else {
                _ = try await Purchases.shared.logOut()
            }
        } catch {
            // logOut throws for already-anonymous users; identity errors are
            // non-fatal, and the entitlement stream keeps reflecting reality.
        }
    }

    func purchase(productId: String) async throws {
        let products = await Purchases.shared.products([productId])
        guard let product = products.first else {
            throw SubscriptionError.productNotFound(productId)
        }
        _ = try await Purchases.shared.purchase(product: product)
    }

    func restore() async throws {
        _ = try await Purchases.shared.restorePurchases()
    }

    func presentCodeRedemptionSheet() {
        #if os(iOS)
        // Apple Offer Codes: opens the App Store redemption sheet. On success
        // RevenueCat refreshes CustomerInfo and the entitlement stream flips.
        Purchases.shared.presentCodeRedemptionSheet()
        #else
        if let url = URL(string: "macappstores://apps.apple.com/redeem") {
            PlatformApplication.openURL(url)
        }
        #endif
    }

    func showManageSubscriptions() async throws {
        guard Purchases.isConfigured else { return }
        try await Purchases.shared.showManageSubscriptions()
    }

    func proPlusProducts() async -> [SubscriptionProduct] {
        guard Purchases.isConfigured else { return [] }
        let products = await Purchases.shared.products(ProPlusCatalog.productIds)
        return Self.ordered(products.map { product in
            let period: SubscriptionProduct.Period
            switch product.subscriptionPeriod?.unit {
            case .month: period = .monthly
            case .year: period = .yearly
            default: period = .other
            }
            return SubscriptionProduct(
                id: product.productIdentifier,
                localizedPrice: product.localizedPriceString,
                period: period
            )
        })
    }

    /// Only the known Pro Plus products, in the order the paywall lists them
    /// (monthly, then yearly). Split from the SDK call so it can be tested.
    nonisolated static func ordered(_ products: [SubscriptionProduct]) -> [SubscriptionProduct] {
        ProPlusCatalog.productIds.compactMap { id in products.first { $0.id == id } }
    }

    // MARK: - Mapping

    private static func entitlement(from info: CustomerInfo) -> Entitlement {
        let pro = info.entitlements[proEntitlementId]
        let proPlus = info.entitlements[ProPlusCatalog.entitlementId]
        let proActive = pro?.isActive == true
        let proPlusActive = proPlus?.isActive == true
        // Pro Plus products unlock both entitlements. The fields below read from
        // whichever one is active, Pro Plus first, so the product id and the
        // expiry describe the subscription the person actually holds.
        let source = proPlusActive ? proPlus : pro
        return Entitlement(
            isPro: proActive || proPlusActive,
            tier: tier(proActive: proActive, proPlusActive: proPlusActive),
            productId: source?.productIdentifier,
            expiresAt: source?.expirationDate,
            updatedAt: Date(),
            store: store(from: source?.store),
            managementURL: info.managementURL
        )
    }

    /// The tier from the two entitlement states. Internal so it can be tested
    /// without a RevenueCat `CustomerInfo`.
    nonisolated static func tier(proActive: Bool, proPlusActive: Bool) -> SubscriptionTier {
        if proPlusActive { return .proPlus }
        return proActive ? .pro : .free
    }

    /// RevenueCat's `Store` to our shared label. The default case is deliberate:
    /// RevenueCat adds stores (external, paddle, galaxy) faster than this app
    /// ships, and an unrecognized one must degrade to "not manageable in the
    /// app" rather than misroute someone to Apple's subscriptions page.
    private static func store(from store: RevenueCat.Store?) -> EntitlementStore {
        switch store {
        case .appStore: return .appStore
        case .macAppStore: return .macAppStore
        case .playStore: return .playStore
        case .stripe: return .stripe
        case .rcBilling: return .rcBilling
        case .promotional: return .promotional
        case .external: return .external
        case .paddle: return .paddle
        default: return .unknown
        }
    }
}
