import XCTest
import SwiftUI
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

    func testFreeExhaustionAndPackRecoveryDoNotDoubleCount() async {
        let box = StubBox()
        let service = makeService(box)
        var wallet = Allowance(tier: .free, allowanceCredits: 10, usedCredits: 10)
        box.stub.allowance = .success(wallet)
        await service.refresh()
        XCTAssertEqual(service.allowance?.level, .empty)
        XCTAssertNil(service.prompt)
        wallet.purchasedCredits = 300
        wallet.remainingCredits = 300
        box.stub.allowance = .success(wallet)
        await service.refresh()
        XCTAssertEqual(service.allowance?.level, .available)
        XCTAssertEqual(AllowanceSettingsRow.detail(for: wallet), "300 credits left")
        wallet.allowanceCredits = 0
        wallet.purchasedCredits = 1
        wallet.remainingCredits = 1
        box.stub.allowance = .success(wallet)
        await service.refresh()
        XCTAssertEqual(service.allowance?.level, .low)
        XCTAssertEqual(service.allowance?.balanceText, "1 credit left")
    }

    func testResetDuringRefreshCannotRestorePreviousBalance() async {
        var continuation: CheckedContinuation<Allowance, Never>?
        let service = AllowanceService(
            transport: .init(fetchAllowance: {
                await withCheckedContinuation { continuation = $0 }
            }, fetchUsage: { _, _ in .init(items: [], nextBefore: nil) }),
            subscriptions: MockSubscriptionService(entitlement: Entitlement(isPro: true)), defaults: defaults)
        let task = Task { await service.refresh() }
        while continuation == nil { await Task.yield() }
        service.reset()
        continuation?.resume(returning: .sample())
        await task.value
        XCTAssertNil(service.allowance)
        XCTAssertNil(service.lastResponse)
    }

    func testBalanceRowRendersAtCompactWidthAndAccessibilitySize() throws {
        for used: Double in [10, 599.999, 600] {
            let service = AllowanceService.preview(allowance: .sample(used: used))
            for scheme in [ColorScheme.light, .dark] {
                for size in [DynamicTypeSize.large, .accessibility3] {
                    let row = AllowanceSettingsRow(service: service, showGuidance: true) {}
                        .frame(width: 320)
                        .environment(\.colorScheme, scheme)
                        .dynamicTypeSize(size)
                    let image = try XCTUnwrap(ImageRenderer(content: row).uiImage)
                    XCTAssertGreaterThanOrEqual(image.size.height, 44)
                    XCTAssertEqual(image.size.width, 320)
                }
            }
        }
    }

    func testRefreshBurstReadsOnceAndResetCancelsScheduledWork() async throws {
        let box = StubBox()
        let service = makeService(box)
        let signedOut = makeService(box)
        signedOut.scheduleRefresh()
        signedOut.reset()
        for _ in 0..<10 { service.scheduleRefresh() }
        try await Task.sleep(for: .seconds(2.5))
        XCTAssertEqual(box.allowanceFetches, 1)
        XCTAssertNotNil(service.allowance)
        XCTAssertNil(signedOut.allowance)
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

    func testUnavailableIsDistinctFromZeroAndRetryCanRecover() async {
        let box = StubBox()
        let service = makeService(box)
        await service.refresh()
        XCTAssertTrue(service.isVisible)

        box.stub.allowance = .failure(ProxyAPIError.httpError(statusCode: 404, body: ""))
        await service.refresh()
        XCTAssertFalse(service.isVisible)
        XCTAssertTrue(service.balanceUnavailable)
        XCTAssertNil(service.prompt)

        box.stub.allowance = .failure(URLError(.notConnectedToInternet))
        await service.refresh()
        XCTAssertFalse(service.isVisible)
        box.stub.allowance = .success(.sample(used: 600))
        await service.refresh()
        XCTAssertFalse(service.balanceUnavailable)
        XCTAssertEqual(service.allowance?.level, .empty)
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
        XCTAssertEqual(service.allowanceCredits(for: .pro), 600)
        XCTAssertEqual(service.allowanceCredits(for: .proPlus), 2200)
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
        XCTAssertTrue(AllowanceUsedView.resetLine(for: dated).hasPrefix("Your monthly credits reset on "))
        XCTAssertEqual(
            AllowanceUsedView.resetLine(for: AllowanceRefusal(reason: .allowanceExhausted)),
            "Check your balance again after any pending requests finish."
        )
    }

    // MARK: - Max products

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

    func testPlanCapacityIsSeparateFromSpendableAndPurchasedCredits() {
        var wallet = Allowance(tier: .pro, allowanceCredits: 600, usedCredits: 312)
        wallet.purchasedCredits = 100
        wallet.remainingCredits = 388
        XCTAssertTrue(wallet.planSummary.contains("600 AI credits / month"))
        XCTAssertEqual(wallet.balanceText, "388 credits left")
        wallet.remainingCredits = 100
        wallet.usedCredits = 600
        XCTAssertEqual(wallet.guidance, "Only requests you start can use purchased credits.")
        XCTAssertEqual(Allowance(tier: .free, allowanceCredits: 30).planSummary, "Free · 30 welcome AI credits")
        XCTAssertTrue(PlanCopy.comparison(pro: 700, max: 900).contains("Pro 700 / Max 900"))
    }

    func testProductionUsageDoesNotRequireAPurchasableBalance() async {
        let box = StubBox()
        box.stub.allowance = .failure(ProxyAPIError.httpError(statusCode: 404, body: ""))
        let period = MeasuredCreditPeriod(startMs: 1, endMs: 2, manual: 3.5, automatic: 0.75)
        box.stub.pages[nil] = .success(.init(measuredPeriod: period, items: [item("call")], nextBefore: nil))
        let model = AllowanceViewModel(service: makeService(box))
        await model.load()
        XCTAssertNil(model.service.allowance)
        XCTAssertEqual(model.measuredPeriod?.total, 4.25)
        XCTAssertEqual(box.allowanceFetches, 0, "Usage-only accounts must not wait for a wallet endpoint")
        XCTAssertEqual(model.items.count, 1)
        box.stub.pages[nil] = .failure(URLError(.notConnectedToInternet))
        await model.loadUsage()
        XCTAssertNil(model.measuredPeriod)
        XCTAssertEqual(model.usageState, .failed)
    }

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
        // The default protocol answer: a service without a store offers no Max.
        let products = await FailingSubscriptions().proPlusProducts()
        XCTAssertTrue(products.isEmpty)
    }

    func testFeatureTitle() {
        XCTAssertEqual(AllowanceViewModel.featureTitle("chat"), "Journal chat")
        XCTAssertEqual(AllowanceViewModel.featureTitle("entry-ai"), "Entry ai")
        XCTAssertEqual(AllowanceViewModel.featureTitle("voice_turn"), "Voice call")
        XCTAssertEqual(AllowanceViewModel.featureTitle(""), "AI")
    }

    func testSubscriptionLabelNamesTheTier() {
        XCTAssertEqual(SubscriptionTier.pro.displayName, "Pro")
        XCTAssertEqual(SubscriptionTier.proPlus.displayName, "Max")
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
