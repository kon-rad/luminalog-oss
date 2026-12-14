import Foundation

/// Where a subscription is billed, and therefore who is allowed to cancel it.
///
/// Raw values match the server's `entitlement.source` labels (`sourceFromStore`
/// in `server/src/routes/revenuecat.ts`) and the RevenueCat Web SDK's `Store`
/// union, so iOS, web, and the server all speak one vocabulary.
enum EntitlementStore: String, Codable, Equatable, Sendable {
    case appStore = "app_store"
    case macAppStore = "mac_app_store"
    case playStore = "play_store"
    case stripe
    case rcBilling = "rc_billing"
    case promotional
    case external
    case paddle
    case unknown

    /// True for the stores Apple requires be managed in the system sheet.
    var isApple: Bool {
        self == .appStore || self == .macAppStore
    }
}

/// Subscription entitlement: a mirror of RevenueCat state
/// (`users/{uid}/entitlements/current` in Firestore, proxy-written).
struct Entitlement: Codable, Equatable, Sendable {
    /// True for every paid tier (Pro and Pro Plus), so each existing gate keeps
    /// working. Use `tier` to tell the two apart.
    var isPro: Bool
    /// Which paid tier is active, read from the `pro_plus` entitlement. `free`
    /// when there is no subscription.
    var tier: SubscriptionTier
    var productId: String?
    var expiresAt: Date?
    var updatedAt: Date
    /// Which rail billed this subscription. Drives where "Manage subscription"
    /// sends the user (design 2026-08-23, section 3).
    var store: EntitlementStore
    /// RevenueCat's management link for this customer. The customer portal for
    /// a Web Billing subscription, Apple's subscriptions page for an App Store
    /// one, and nil when there is nothing to manage.
    var managementURL: URL?

    /// `tier` defaults from `isPro`, so a call site that only knows "pro or not"
    /// keeps compiling and reads as plain Pro.
    init(
        isPro: Bool = false,
        tier: SubscriptionTier? = nil,
        productId: String? = nil,
        expiresAt: Date? = nil,
        updatedAt: Date = Date(),
        store: EntitlementStore = .unknown,
        managementURL: URL? = nil
    ) {
        self.isPro = isPro
        self.tier = tier ?? (isPro ? .pro : .free)
        self.productId = productId
        self.expiresAt = expiresAt
        self.updatedAt = updatedAt
        self.store = store
        self.managementURL = managementURL
    }

    private enum CodingKeys: String, CodingKey {
        case isPro, tier, productId, expiresAt, updatedAt, store, managementURL
    }

    /// A stored value written before tiers existed has no `tier`; it reads as
    /// Pro when `isPro` is set.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isPro = try c.decode(Bool.self, forKey: .isPro)
        let storedTier = (try? c.decodeIfPresent(String.self, forKey: .tier)).flatMap { $0 }
            .flatMap(SubscriptionTier.init(rawValue:))
        tier = storedTier ?? (isPro ? .pro : .free)
        productId = try c.decodeIfPresent(String.self, forKey: .productId)
        expiresAt = try c.decodeIfPresent(Date.self, forKey: .expiresAt)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        store = try c.decode(EntitlementStore.self, forKey: .store)
        managementURL = try c.decodeIfPresent(URL.self, forKey: .managementURL)
    }
}

/// A subscription product the store returned, with the store's own price text.
/// The app never prints a price it did not get from the store.
struct SubscriptionProduct: Equatable, Identifiable, Sendable {

    enum Period: Equatable, Sendable { case monthly, yearly, other }

    var id: String
    /// Localized price from StoreKit, for example "$49.99".
    var localizedPrice: String
    var period: Period

    /// "$49.99 a month", "$499.99 a year", or the bare price for another period.
    var priceLabel: String {
        switch period {
        case .monthly: return "\(localizedPrice) a month"
        case .yearly: return "\(localizedPrice) a year"
        case .other: return localizedPrice
        }
    }
}

/// Store identifiers of the Pro Plus tier. Both products also unlock `pro`.
enum ProPlusCatalog {
    static let entitlementId = "pro_plus"
    static let monthlyProductId = "com.luminalog.proplus.monthly"
    static let yearlyProductId = "com.luminalog.proplus.yearly"
    static let productIds = [monthlyProductId, yearlyProductId]

    /// Credit amounts used in copy only until the server catalog has loaded
    /// (`GET /v1/credits`); the catalog value wins whenever it is known.
    static let fallbackAllowanceCredits: [SubscriptionTier: Double] = [.pro: 2_000, .proPlus: 6_000]

    static func allowanceCredits(for tier: SubscriptionTier, allowance: Allowance?) -> Double {
        allowance?.catalogAllowance(for: tier) ?? fallbackAllowanceCredits[tier] ?? 0
    }
}
