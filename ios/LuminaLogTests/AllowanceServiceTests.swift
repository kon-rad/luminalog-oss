import XCTest
@testable import LuminaLog

/// What the app shows for each answer of `GET /v1/credits`, what a refused
/// call raises, and the usage list's states. All data is synthetic.
@MainActor
final class AllowanceServiceTests: XCTestCase {

    private struct Stub {
        var allowance: Result<Allowance, Error> = .success(.sample())
        var pages: [Int64?: Result<AllowanceUsagePage, Error>] = [:]
    }

    private final class StubBox {
        var stub = Stub()
        var allowanceFetches = 0
        var usageRequests: [Int64?] = []
    }

    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() async throws {
        suiteName = "allowance-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func makeService(
        _ box: StubBox,
        subscriptions: MockSubscriptionService? = nil
    ) -> AllowanceService {
        AllowanceService(
            transport: AllowanceService.Transport(
                fetchAllowance: {
                    box.allowanceFetches += 1
                    return try box.stub.allowance.get()
                },
                fetchUsage: { _, before in
                    box.usageRequests.append(before)
                    guard let page = box.stub.pages[before] else { return AllowanceUsagePage(items: [], nextBefore: nil) }
                    return try page.get()
                }
            ),
            subscriptions: subscriptions ?? MockSubscriptionService(entitlement: Entitlement(isPro: true)),
            defaults: defaults
        )
    }

    private func item(_ id: String, origin: String = "user") -> AllowanceUsageItem {
        AllowanceUsageItem(id: id, atMs: 1_765_800_000_000, feature: "chat", origin: origin, credits: 1, model: nil)
    }

    // MARK: - Visibility

    func testNothingIsShownBeforeTheServerAnswers() {
        let service = makeService(StubBox())
        XCTAssertFalse(service.isVisible)
        XCTAssertNil(service.allowance)
    }

    func testAPaidTierShowsTheMeter() async {
        let box = StubBox()
        let service = makeService(box)
        await service.refresh()
        XCTAssertTrue(service.isVisible)
        XCTAssertEqual(service.allowance?.tier, .pro)

        box.stub.allowance = .success(.sample(tier: .proPlus))
        await service.refresh()
        XCTAssertEqual(service.allowance?.tier, .proPlus)
    }

    func testTheFreeTierShowsNoMeterButKeepsTheCatalog() async {
        let box = StubBox()
        box.stub.allowance = .success(Allowance(tier: .free, catalog: ["pro_plus": .init(allowanceCredits: 7500)]))
        let service = makeService(box)
        await service.refresh()
        XCTAssertFalse(service.isVisible)
        XCTAssertEqual(service.allowanceCredits(for: .proPlus), 7500)
    }

    func testAFailedRequestOrA404HidesTheMeterSilently() async {
        let box = StubBox()
        let service = makeService(box)
        await service.refresh()
        XCTAssertTrue(service.isVisible)

        box.stub.allowance = .failure(ProxyAPIError.httpError(statusCode: 404, body: ""))
        await service.refresh()
        XCTAssertFalse(service.isVisible)
        XCTAssertNil(service.prompt)

        box.stub.allowance = .failure(URLError(.notConnectedToInternet))
        await service.refresh()
        XCTAssertFalse(service.isVisible)
    }

    func testResetForgetsThePreviousAccount() async {
        let service = makeService(StubBox())
        await service.refresh()
        service.handle(AllowanceRefusal(reason: .allowanceExhausted))
        service.reset()
        XCTAssertNil(service.allowance)
        XCTAssertNil(service.lastResponse)
        XCTAssertNil(service.prompt)
    }

    func testCopyFallsBackUntilTheCatalogLoads() async {
        let service = makeService(StubBox())
        XCTAssertEqual(service.allowanceCredits(for: .pro), 2000)
        XCTAssertEqual(service.allowanceCredits(for: .proPlus), 6000)
    }

    // MARK: - Refusals

    func testExhaustedRaisesTheAllowanceScreen() {
        let service = makeService(StubBox())
        let refusal = AllowanceRefusal(reason: .allowanceExhausted, tier: .pro, resetsAtMs: 1_768_435_200_000, upgradeTier: .proPlus)
        service.handle(refusal)
        XCTAssertEqual(service.prompt, .allowanceUsed(refusal))
    }

    func testProRequiredRaisesThePaywall() {
        let service = makeService(StubBox())
        service.handle(AllowanceRefusal(reason: .proRequired))
        XCTAssertEqual(service.prompt, .subscriptionRequired)
    }

    func testReservedRaisesNothing() {
        let service = makeService(StubBox())
        service.handle(AllowanceRefusal(reason: .allowanceReserved))
        XCTAssertNil(service.prompt)
    }

    func testASecondRefusalDoesNotReplaceTheScreenAlreadyUp() {
        let service = makeService(StubBox())
        let first = AllowanceRefusal(reason: .allowanceExhausted, resetsAtMs: 1)
        service.handle(first)
        service.handle(AllowanceRefusal(reason: .allowanceExhausted, resetsAtMs: 2))
        service.handle(AllowanceRefusal(reason: .proRequired))
        XCTAssertEqual(service.prompt, .allowanceUsed(first))
    }

    func testUpgradeIsOfferedOnlyWithAnUpgradeTierAndAProduct() {
        let product = SubscriptionProduct(id: ProPlusCatalog.monthlyProductId, localizedPrice: "$0.00", period: .monthly)
        let pro = AllowanceRefusal(reason: .allowanceExhausted, tier: .pro, upgradeTier: .proPlus)
        let plus = AllowanceRefusal(reason: .allowanceExhausted, tier: .proPlus, upgradeTier: nil)
        XCTAssertTrue(AllowanceUsedView.offersUpgrade(refusal: pro, products: [product]))
        XCTAssertFalse(AllowanceUsedView.offersUpgrade(refusal: pro, products: []))
        XCTAssertFalse(AllowanceUsedView.offersUpgrade(refusal: plus, products: [product]))
    }

    func testResetLine() {
        let dated = AllowanceRefusal(reason: .allowanceExhausted, resetsAtMs: 1_768_435_200_000)
        XCTAssertTrue(AllowanceUsedView.resetLine(for: dated).hasPrefix("Your credits reset on "))
        XCTAssertEqual(
            AllowanceUsedView.resetLine(for: AllowanceRefusal(reason: .allowanceExhausted)),
            "Your credits reset at the start of your next month."
        )
    }

    // MARK: - Pro Plus products

    func testProPlusIsOfferedOnlyWhenTheStoreReturnsIt() async {
        let subscriptions = MockSubscriptionService(entitlement: Entitlement(isPro: true))
        let service = makeService(StubBox(), subscriptions: subscriptions)
        await service.refresh()
        await service.loadProducts()
        XCTAssertFalse(service.canOfferProPlus)

        subscriptions.proPlusProductsToReturn = [
            SubscriptionProduct(id: ProPlusCatalog.monthlyProductId, localizedPrice: "$0.00", period: .monthly)
        ]
        await service.loadProducts()
        XCTAssertTrue(service.canOfferProPlus)
    }

    func testProPlusIsNotOfferedToAProPlusAccount() async {
        let box = StubBox()
        box.stub.allowance = .success(.sample(tier: .proPlus))
        let subscriptions = MockSubscriptionService(
            entitlement: Entitlement(isPro: true, tier: .proPlus),
            proPlusProducts: [SubscriptionProduct(id: ProPlusCatalog.monthlyProductId, localizedPrice: "$0.00", period: .monthly)]
        )
        let service = makeService(box, subscriptions: subscriptions)
        await service.refresh()
        await service.loadProducts()
        XCTAssertFalse(service.canOfferProPlus)
    }

    func testPurchaseBuysTheProductAndRereadsTheAllowance() async throws {
        let box = StubBox()
        let subscriptions = MockSubscriptionService(entitlement: Entitlement(isPro: true))
        subscriptions.purchaseDelayNanoseconds = 0
        let service = makeService(box, subscriptions: subscriptions)
        let product = SubscriptionProduct(id: ProPlusCatalog.yearlyProductId, localizedPrice: "$0.00", period: .yearly)

        try await service.purchase(product)
        XCTAssertEqual(subscriptions.purchasedProductIds, [ProPlusCatalog.yearlyProductId])
        XCTAssertGreaterThanOrEqual(box.allowanceFetches, 1)
    }

    // MARK: - Automatic processing switch

    func testTheSwitchDefaultsOnAndPersists() {
        let service = makeService(StubBox())
        XCTAssertTrue(service.automaticProcessingEnabled)
        XCTAssertFalse(service.isAutomaticProcessingPaused)

        service.automaticProcessingEnabled = false
        XCTAssertFalse(AutomaticProcessingPolicy.isEnabled(in: defaults))
        XCTAssertTrue(service.isAutomaticProcessingPaused)
        // A new instance reads the stored choice.
        XCTAssertFalse(makeService(StubBox()).automaticProcessingEnabled)
    }

    func testAHiddenSwitchStopsPausing() async {
        let box = StubBox()
        let service = makeService(box)
        service.automaticProcessingEnabled = false
        await service.refresh()
        XCTAssertTrue(service.isAutomaticProcessingPaused)

        // The server no longer answers, so the row is gone: a switch the person
        // cannot reach must not keep automatic processing off.
        box.stub.allowance = .failure(ProxyAPIError.httpError(statusCode: 404, body: ""))
        await service.refresh()
        XCTAssertFalse(service.isAutomaticProcessingPaused)
    }

    // MARK: - Usage list view model

    func testUsageLoadsAndPages() async {
        let box = StubBox()
        box.stub.pages[nil] = .success(AllowanceUsagePage(items: [item("a"), item("b", origin: "background")], nextBefore: 100))
        box.stub.pages[100] = .success(AllowanceUsagePage(items: [item("b"), item("c")], nextBefore: nil))
        let viewModel = AllowanceViewModel(service: makeService(box))
        XCTAssertEqual(viewModel.usageState, .idle)

        await viewModel.load()
        XCTAssertEqual(viewModel.usageState, .loaded)
        XCTAssertEqual(viewModel.items.map(\.id), ["a", "b"])
        XCTAssertTrue(viewModel.canLoadMore)

        await viewModel.loadMore()
        // A repeated id is not listed twice.
        XCTAssertEqual(viewModel.items.map(\.id), ["a", "b", "c"])
        XCTAssertFalse(viewModel.canLoadMore)
        XCTAssertEqual(box.usageRequests, [nil, 100])
    }

    func testUsageFilter() async {
        let box = StubBox()
        box.stub.pages[nil] = .success(AllowanceUsagePage(
            items: [item("a"), item("b", origin: "background"), item("c")], nextBefore: nil))
        let viewModel = AllowanceViewModel(service: makeService(box))
        await viewModel.loadUsage()

        viewModel.filter = .asked
        XCTAssertEqual(viewModel.visibleItems.map(\.id), ["a", "c"])
        viewModel.filter = .automatic
        XCTAssertEqual(viewModel.visibleItems.map(\.id), ["b"])
        viewModel.filter = .all
        XCTAssertEqual(viewModel.visibleItems.count, 3)
    }

    func testAFailedUsageListCanBeRetried() async {
        let box = StubBox()
        box.stub.pages[nil] = .failure(URLError(.timedOut))
        let viewModel = AllowanceViewModel(service: makeService(box))
        await viewModel.loadUsage()
        XCTAssertEqual(viewModel.usageState, .failed)
        XCTAssertFalse(viewModel.canLoadMore)

        box.stub.pages[nil] = .success(AllowanceUsagePage(items: [item("a")], nextBefore: nil))
        await viewModel.loadUsage()
        XCTAssertEqual(viewModel.usageState, .loaded)
        XCTAssertEqual(viewModel.items.map(\.id), ["a"])
    }

    func testAFailedPurchaseSetsAMessageAndClearsTheSpinner() async {
        final class FailingSubscriptions: SubscriptionService {
            func entitlementStream() -> AsyncStream<Entitlement> { AsyncStream { _ in } }
            func setUser(_ uid: String?) async {}
            func purchase(productId: String) async throws { throw URLError(.badServerResponse) }
            func restore() async throws {}
            func presentCodeRedemptionSheet() {}
            func showManageSubscriptions() async {}
        }
        let service = AllowanceService(
            transport: .unavailable, subscriptions: FailingSubscriptions(), defaults: defaults)
        let viewModel = AllowanceViewModel(service: service)
        await viewModel.purchase(
            SubscriptionProduct(id: ProPlusCatalog.monthlyProductId, localizedPrice: "$0.00", period: .monthly))
        XCTAssertNotNil(viewModel.purchaseError)
        XCTAssertNil(viewModel.purchasingProductId)
        // The default protocol answer: a service without a store offers no Pro Plus.
        let products = await FailingSubscriptions().proPlusProducts()
        XCTAssertTrue(products.isEmpty)
    }

    func testFeatureTitle() {
        XCTAssertEqual(AllowanceViewModel.featureTitle("chat"), "Chat")
        XCTAssertEqual(AllowanceViewModel.featureTitle("entry-ai"), "Entry ai")
        XCTAssertEqual(AllowanceViewModel.featureTitle("voice_turn"), "Voice turn")
        XCTAssertEqual(AllowanceViewModel.featureTitle(""), "AI")
    }

    func testSubscriptionLabelNamesTheTier() {
        XCTAssertEqual(SubscriptionTier.pro.displayName, "Pro")
        XCTAssertEqual(SubscriptionTier.proPlus.displayName, "Pro Plus")
    }

    func testUsagePathMatchesTheContract() {
        XCTAssertEqual(AllowanceService.creditsPath, "/v1/credits")
        XCTAssertEqual(AllowanceService.usagePath(limit: 50, before: nil), "/v1/credits/usage?limit=50")
        XCTAssertEqual(
            AllowanceService.usagePath(limit: 50, before: 1_765_790_000_000),
            "/v1/credits/usage?limit=50&before=1765790000000"
        )
    }
}
