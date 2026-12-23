import Foundation

/// Subscription state and purchases: RevenueCat in production,
/// an in-memory mock in demo mode.
@MainActor
protocol SubscriptionService: AnyObject {

    /// Emits the current entitlement immediately, then on every change.
    func entitlementStream() -> AsyncStream<Entitlement>

    /// Align the subscription identity with the signed-in user. Call with the
    /// uid on sign-in and nil on sign-out (wired to auth-state changes in the
    /// auth task). Until this is called the identity may be anonymous/stale.
    func setUser(_ uid: String?) async

    func purchase(productId: String) async throws

    func restore() async throws

    /// Present the App Store code-redemption sheet (Apple Offer Codes). A
    /// successful redemption flips the entitlement via the customer-info stream.
    func presentCodeRedemptionSheet()

    /// Present StoreKit's manage-subscriptions sheet for an App Store
    /// subscription. Only called on the Apple branch of
    /// `ProfileViewModel.manageDestination`: a web-billed subscription opens
    /// RevenueCat's customer portal in the browser instead, which the view does
    /// with `openURL`.
    func showManageSubscriptions() async throws

    /// The Pro Plus products the store actually returns, monthly first. Empty
    /// when the products do not exist yet or the store is unreachable; the Pro
    /// Plus purchase option is shown only when this is not empty.
    func proPlusProducts() async -> [SubscriptionProduct]
}

extension SubscriptionService {
    /// Implementations without a store offer no Pro Plus.
    func proPlusProducts() async -> [SubscriptionProduct] { [] }
}
