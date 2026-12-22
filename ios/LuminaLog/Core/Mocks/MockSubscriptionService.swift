import Foundation

/// In-memory `SubscriptionService` for demo mode: purchases succeed instantly.
@MainActor
final class MockSubscriptionService: SubscriptionService {

    private var entitlement: Entitlement
    private var continuations: [UUID: AsyncStream<Entitlement>.Continuation] = [:]

    /// Pro Plus products the mock store returns. Empty by default, like a store
    /// where the products do not exist yet.
    var proPlusProductsToReturn: [SubscriptionProduct]
    /// Every purchased product id, in call order.
    private(set) var purchasedProductIds: [String] = []
    /// Zero in tests so a purchase resolves at once.
    var purchaseDelayNanoseconds: UInt64 = 700_000_000

    init(entitlement: Entitlement = Entitlement(), proPlusProducts: [SubscriptionProduct] = []) {
        self.entitlement = entitlement
        self.proPlusProductsToReturn = proPlusProducts
    }

    func proPlusProducts() async -> [SubscriptionProduct] { proPlusProductsToReturn }

    // MARK: - SubscriptionService

    func entitlementStream() -> AsyncStream<Entitlement> {
        AsyncStream { continuation in
            let key = UUID()
            continuations[key] = continuation
            continuation.onTermination = { [weak self] _ in
                // onTermination runs off the main actor; hop back before
                // touching main-actor state.
                Task { @MainActor in
                    self?.continuations[key] = nil
                }
            }
            continuation.yield(entitlement)
        }
    }

    /// Every `setUser` argument in call order, so tests can assert that the
    /// session keeps the subscription identity in sync with auth changes.
    private(set) var setUserCalls: [String?] = []

    func setUser(_ uid: String?) async {
        // Demo mode has no external subscription identity; just record the call.
        setUserCalls.append(uid)
    }

    func purchase(productId: String) async throws {
        if purchaseDelayNanoseconds > 0 { try? await Task.sleep(nanoseconds: purchaseDelayNanoseconds) }
        purchasedProductIds.append(productId)
        entitlement = Entitlement(
            isPro: true,
            tier: ProPlusCatalog.productIds.contains(productId) ? .proPlus : .pro,
            productId: productId,
            expiresAt: Calendar.current.date(byAdding: .month, value: 1, to: Date()),
            updatedAt: Date()
        )
        broadcast()
    }

    func restore() async throws {
        try? await Task.sleep(nanoseconds: 500_000_000)
        broadcast()
    }

    func presentCodeRedemptionSheet() {
        // Demo mode has no App Store; redemption is a no-op.
    }

    /// Number of times the manage-subscriptions sheet was requested, so tests
    /// can assert the Apple branch routed into StoreKit and not the browser.
    private(set) var showManageSubscriptionsCount = 0

    func showManageSubscriptions() async {
        showManageSubscriptionsCount += 1
    }

    // MARK: - Broadcast

    private func broadcast() {
        for continuation in continuations.values {
            continuation.yield(entitlement)
        }
    }
}
