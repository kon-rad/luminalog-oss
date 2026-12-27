import Foundation
import SwiftUI
import os

/// What the app raises when the server refuses a call the person asked for.
enum AllowancePrompt: Identifiable, Equatable {
    /// The month's credits are used: reset date, upgrade, on-device models.
    case allowanceUsed(AllowanceRefusal)
    /// No subscription: the existing paywall.
    case subscriptionRequired

    var id: String {
        switch self {
        case .allowanceUsed: return "allowance-used"
        case .subscriptionRequired: return "subscription-required"
        }
    }
}

/// The monthly AI allowance of the signed-in account (Pro and Max).
///
/// Sits beside the paused Voice Credits code (`CreditService`) and shares
/// nothing with it. The server is the only authority: this class fetches,
/// publishes and never computes a balance.
///
/// Free accounts with a monthly grant or a top-up also have a meter.
@MainActor
final class AllowanceService: ObservableObject {

    /// The two requests, as closures so tests and previews need no network.
    struct Transport {
        var fetchAllowance: () async throws -> Allowance
        var fetchUsage: (_ limit: Int, _ before: Int64?) async throws -> AllowanceUsagePage

        /// A transport with no server behind it: every request fails, so
        /// nothing is ever shown (mock wiring, previews without data).
        static let unavailable = Transport(
            fetchAllowance: { throw ProxyAPIError.emptyResponse },
            fetchUsage: { _, _ in throw ProxyAPIError.emptyResponse }
        )

        static func live(api: ProxyAPIClient) -> Transport {
            Transport(
                fetchAllowance: { try await api.get(path: AllowanceService.creditsPath) },
                fetchUsage: { limit, before in
                    try await api.get(path: AllowanceService.usagePath(limit: limit, before: before))
                }
            )
        }
    }

    static let creditsPath = "/v1/credits"
    static let usagePageSize = 50

    static func usagePath(limit: Int, before: Int64?) -> String {
        var path = "/v1/credits/usage?limit=\(limit)"
        if let before { path += "&before=\(before)" }
        return path
    }

    /// The allowance to show, or nil when nothing should be shown.
    @Published private(set) var allowance: Allowance?
    @Published private(set) var balanceUnavailable = false
    /// The last successful answer whatever its tier, for the catalog amounts in
    /// paywall copy. Nil until one request has succeeded.
    @Published private(set) var lastResponse: Allowance?
    /// Max products the store returned. Empty hides every purchase option.
    @Published private(set) var proPlusProducts: [SubscriptionProduct] = []
    /// The screen to raise for a refused call. Bound by `allowancePrompts`.
    @Published var prompt: AllowancePrompt?
    /// The person's switch for automatic AI processing.
    @Published var automaticProcessingEnabled: Bool {
        didSet { defaults.set(automaticProcessingEnabled, forKey: AutomaticProcessingPolicy.enabledKey) }
    }

    private let transport: Transport
    private let subscriptions: SubscriptionService
    private let defaults: UserDefaults
    /// True once a request has finished and the meter is not shown. Read off the
    /// main actor by the API client, hence the lock.
    private let meterKnownHidden = OSAllocatedUnfairLock(initialState: false)

    init(
        transport: Transport,
        subscriptions: SubscriptionService,
        defaults: UserDefaults = .standard
    ) {
        self.transport = transport
        self.subscriptions = subscriptions
        self.defaults = defaults
        self.automaticProcessingEnabled = AutomaticProcessingPolicy.isEnabled(in: defaults)
    }

    /// True when the allowance UI may be shown.
    var isVisible: Bool { allowance != nil }

    /// Whether automatic generation calls are refused on the device. The switch
    /// only counts while its row can be seen: if the server stops answering
    /// (an older server after a rollback) the row is hidden, and a switch the
    /// person can no longer reach must not keep pausing their app.
    nonisolated var isAutomaticProcessingPaused: Bool {
        !AutomaticProcessingPolicy.isEnabled(in: defaults) && !meterKnownHidden.withLock { $0 }
    }

    // MARK: - Loading

    private var refreshID = UUID()
    private var pendingRefresh: Task<Void, Never>?

    func scheduleRefresh() {
        guard pendingRefresh == nil else { return }
        pendingRefresh = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            self?.pendingRefresh = nil
            await self?.refresh()
        }
    }

    /// Fetches the allowance. Never throws and never shows an error.
    func refresh() async {
        let id = UUID()
        refreshID = id
        do {
            let response = try await transport.fetchAllowance()
            guard refreshID == id else { return }
            balanceUnavailable = false
            lastResponse = response
            allowance = (response.hasSubscription || response.allowanceCredits > 0 || response.remainingCredits > 0) ? response : nil
        } catch {
            guard refreshID == id else { return }
            balanceUnavailable = true
            allowance = nil
        }
        let hidden = allowance == nil
        meterKnownHidden.withLock { $0 = hidden }
    }

    /// Asks the store for the Max products. Empty when they do not exist.
    func loadProducts() async {
        proPlusProducts = await subscriptions.proPlusProducts()
    }

    /// Forgets everything about the previous account (sign-out, account switch).
    func reset() {
        refreshID = UUID()
        pendingRefresh?.cancel()
        pendingRefresh = nil
        allowance = nil
        balanceUnavailable = false
        lastResponse = nil
        prompt = nil
        meterKnownHidden.withLock { $0 = false }
    }

    func usage(before: Int64? = nil) async throws -> AllowanceUsagePage {
        try await transport.fetchUsage(Self.usagePageSize, before)
    }

    // MARK: - Refusals

    /// Raises the screen for a refused call the person asked for. Automatic
    /// calls never reach this (the API client filters them out).
    func handle(_ refusal: AllowanceRefusal) {
        switch refusal.reason {
        case .allowanceExhausted:
            // Several calls of one action can be refused together: raise one screen.
            if prompt == nil { prompt = .allowanceUsed(refusal) }
            Task { await refresh() }
        case .proRequired:
            if prompt == nil { prompt = .subscriptionRequired }
        case .allowanceReserved:
            break
        }
    }

    // MARK: - Upgrade

    /// True when a Max purchase can be offered to this account.
    var canOfferProPlus: Bool {
        !proPlusProducts.isEmpty && allowance?.tier != .proPlus
    }

    /// Monthly credits of a tier for copy: the server catalog when it is
    /// loaded, the compiled fallback only until then.
    func allowanceCredits(for tier: SubscriptionTier) -> Double {
        ProPlusCatalog.allowanceCredits(for: tier, allowance: lastResponse)
    }

    /// Buys a Max product, then re-reads the allowance. The server grants
    /// the larger allowance from the store's own notification, so the first
    /// read can still show the old tier; a second read follows shortly after.
    func purchase(_ product: SubscriptionProduct) async throws {
        Analytics.capture(.purchaseStarted(productId: product.id))
        try await subscriptions.purchase(productId: product.id)
        await refresh()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            await self?.refresh()
        }
    }
}

// MARK: - Environment

private struct AllowanceServiceKey: EnvironmentKey {
    static let defaultValue: AllowanceService? = nil
}

extension EnvironmentValues {
    /// The allowance service, when the surrounding app wired one. Optional so
    /// the paywall still renders in previews and screenshot mode without it.
    var allowanceService: AllowanceService? {
        get { self[AllowanceServiceKey.self] }
        set { self[AllowanceServiceKey.self] = newValue }
    }
}

// MARK: - Preview data (synthetic)

extension Allowance {
    /// Synthetic account for previews and tests.
    static func sample(
        tier: SubscriptionTier = .pro,
        used: Double = 412.5,
        userUsed: Double = 300.25,
        resetsAtMs: Int64? = 1_768_435_200_000
    ) -> Allowance {
        let total: Double = tier == .proPlus ? 2_200 : 600
        return Allowance(
            tier: tier,
            allowanceCredits: total,
            usedCredits: used,
            remainingCredits: max(0, total - used),
            userUsedCredits: userUsed,
            backgroundUsedCredits: max(0, used - userUsed),
            backgroundReserveCredits: total * 0.15,
            periodStartMs: 1_765_756_800_000,
            resetsAtMs: resetsAtMs,
            catalog: ["pro": .init(allowanceCredits: 2_000), "pro_plus": .init(allowanceCredits: 6_000)]
        )
    }
}

extension AllowanceService {
    /// Synthetic service for previews: fixed numbers, no network, no store.
    static func preview(
        allowance: Allowance? = .sample(),
        usage: [AllowanceUsageItem] = [
            AllowanceUsageItem(id: "u1", atMs: 1_765_800_000_000, feature: "chat", origin: "user", credits: 1.22, model: "sample-model"),
            AllowanceUsageItem(id: "u2", atMs: 1_765_796_000_000, feature: "entry-ai", origin: "background", credits: 0.4, model: "sample-model"),
            AllowanceUsageItem(id: "u3", atMs: 1_765_790_000_000, feature: "voice-turn", origin: "user", credits: 3.05, model: nil)
        ],
        proPlusProducts: [SubscriptionProduct] = [
            SubscriptionProduct(id: ProPlusCatalog.monthlyProductId, localizedPrice: "$0.00", period: .monthly),
            SubscriptionProduct(id: ProPlusCatalog.yearlyProductId, localizedPrice: "$0.00", period: .yearly)
        ]
    ) -> AllowanceService {
        let service = AllowanceService(
            transport: Transport(
                fetchAllowance: {
                    guard let allowance else { throw ProxyAPIError.emptyResponse }
                    return allowance
                },
                fetchUsage: { _, _ in AllowanceUsagePage(items: usage, nextBefore: nil) }
            ),
            subscriptions: MockSubscriptionService(
                entitlement: Entitlement(isPro: true),
                proPlusProducts: proPlusProducts
            ),
            defaults: UserDefaults(suiteName: "allowance-preview") ?? .standard
        )
        service.allowance = allowance.flatMap { $0.hasSubscription ? $0 : nil }
        service.lastResponse = allowance
        service.proPlusProducts = proPlusProducts
        return service
    }
}
