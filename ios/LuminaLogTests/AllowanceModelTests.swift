import XCTest
@testable import LuminaLog

/// Decoding of the allowance contract: `GET /v1/credits`, the usage list and
/// the 402 bodies. All values are synthetic.
final class AllowanceModelTests: XCTestCase {

    private func decode<T: Decodable>(_ json: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    func testPeriodTotalAddsPackSpendingWithoutCountingUnspentCredits() throws {
        let balance: Allowance = try decode(#"{"tier":"free","remainingCredits":299.75,"usedCredits":10,"purchasedUsedCredits":0.25,"purchasedCredits":299.75}"#)
        XCTAssertEqual(balance.totalUsedCredits, 10.25)
        XCTAssertEqual(balance.purchasedUsedCredits, 0.25)
    }

    func testDecodesTheCreditsResponse() throws {
        let allowance: Allowance = try decode("""
        {
          "tier": "pro",
          "allowanceCredits": 2000,
          "usedCredits": 412.5,
          "remainingCredits": 1587.5,
          "userUsedCredits": 300.25,
          "backgroundUsedCredits": 112.25,
          "backgroundReserveCredits": 300,
          "periodStartMs": 1765756800000,
          "resetsAtMs": 1768435200000,
          "catalog": { "pro": { "allowanceCredits": 2000 }, "pro_plus": { "allowanceCredits": 6000 } }
        }
        """)
        XCTAssertEqual(allowance.tier, .pro)
        XCTAssertEqual(allowance.allowanceCredits, 2000)
        XCTAssertEqual(allowance.usedCredits, 412.5)
        XCTAssertEqual(allowance.totalUsedCredits, 412.5)
        XCTAssertEqual(allowance.remainingCredits, 1587.5)
        XCTAssertEqual(allowance.userUsedCredits, 300.25)
        XCTAssertEqual(allowance.backgroundUsedCredits, 112.25)
        XCTAssertEqual(allowance.backgroundReserveCredits, 300)
        XCTAssertEqual(allowance.periodStartMs, 1_765_756_800_000)
        XCTAssertEqual(allowance.resetsAt, Date(timeIntervalSince1970: 1_768_435_200))
        XCTAssertEqual(allowance.catalogAllowance(for: .proPlus), 6000)
        XCTAssertTrue(allowance.hasSubscription)
        XCTAssertEqual(allowance.usedFraction, 412.5 / 2000, accuracy: 0.0001)
    }

    func testFreeTierHasNullPeriodAndNoSubscription() throws {
        let allowance: Allowance = try decode("""
        { "tier": "free", "allowanceCredits": 0, "usedCredits": 0, "remainingCredits": 0,
          "userUsedCredits": 0, "backgroundUsedCredits": 0, "backgroundReserveCredits": 0,
          "periodStartMs": null, "resetsAtMs": null, "catalog": {} }
        """)
        XCTAssertEqual(allowance.tier, .free)
        XCTAssertFalse(allowance.hasSubscription)
        XCTAssertNil(allowance.resetsAt)
        XCTAssertEqual(allowance.usedFraction, 0)
    }

    func testProPlusTierDecodes() throws {
        let allowance: Allowance = try decode(#"{ "tier": "pro_plus", "allowanceCredits": 6000, "remainingCredits": 6000 }"#)
        XCTAssertEqual(allowance.tier, .proPlus)
        XCTAssertTrue(allowance.hasSubscription)
        // Fields a server leaves out read as zero and an empty catalog.
        XCTAssertEqual(allowance.usedCredits, 0)
        XCTAssertNil(allowance.catalogAllowance(for: .pro))
    }

    func testAnUnknownTierReadsAsFree() throws {
        let allowance: Allowance = try decode(#"{ "tier": "team", "allowanceCredits": 9000, "remainingCredits": 9000 }"#)
        XCTAssertEqual(allowance.tier, .free)
        XCTAssertFalse(allowance.hasSubscription)
    }

    func testMissingBalanceIsNotExhaustion() {
        XCTAssertThrowsError(try JSONDecoder().decode(Allowance.self, from: Data(#"{"tier":"pro"}"#.utf8)))
    }

    func testThresholdsAndFractionalCredits() {
        for total: Double in [10, 30, 600, 2200] {
            var value = Allowance(allowanceCredits: total, remainingCredits: total * 0.1 + 0.01)
            XCTAssertEqual(value.level, .available)
            XCTAssertNil(value.guidance)
            value.remainingCredits = total * 0.1
            XCTAssertEqual(value.level, .low)
            XCTAssertNotNil(value.guidance)
            value.remainingCredits = 0.001
            XCTAssertTrue(value.balanceText.hasPrefix("<"))
            XCTAssertEqual(value.level, .low)
            for amount: Double in [0, -1] {
                value.remainingCredits = amount
                XCTAssertEqual(value.level, .empty)
                XCTAssertEqual(value.balanceText, "0 credits left")
                XCTAssertTrue(value.guidance?.contains("journal") == true)
            }
        }
    }

    func testUsedFractionIsClamped() {
        XCTAssertEqual(Allowance(tier: .pro, allowanceCredits: 2000, usedCredits: 2600).usedFraction, 1)
        XCTAssertEqual(Allowance(tier: .pro, allowanceCredits: 2000, usedCredits: -5).usedFraction, 0)
    }

    func testMeasuredPeriodDoesNotDependOnVisibleHistoryPage() throws {
        let page: AllowanceUsagePage = try decode(#"{"measuredPeriod":{"startMs":1,"endMs":2,"manual":1.25,"automatic":2},"items":[]}"#)
        XCTAssertEqual(page.measuredPeriod?.total, 3.25)
    }

    func testDecodesTheUsagePage() throws {
        let page: AllowanceUsagePage = try decode("""
        { "items": [
            { "id": "abc", "atMs": 1765800000000, "feature": "chat", "origin": "user", "credits": 1.22, "model": "sample-model" },
            { "id": "def", "atMs": 1765790000000, "feature": "entry-ai", "origin": "background", "credits": 0.4 }
          ], "nextBefore": 1765790000000 }
        """)
        XCTAssertEqual(page.items.count, 2)
        XCTAssertEqual(page.items[0].id, "abc")
        XCTAssertEqual(page.items[0].credits, 1.22)
        XCTAssertFalse(page.items[0].isAutomatic)
        XCTAssertTrue(page.items[1].isAutomatic)
        XCTAssertNil(page.items[1].model)
        XCTAssertEqual(page.nextBefore, 1_765_790_000_000)
    }

    func testLastUsagePageHasNoCursor() throws {
        let page: AllowanceUsagePage = try decode(#"{ "items": [], "nextBefore": null }"#)
        XCTAssertTrue(page.items.isEmpty)
        XCTAssertNil(page.nextBefore)
    }

    // MARK: - 402 bodies

    func testDecodesAllowanceExhausted() {
        let refusal = AllowanceRefusal.decode(statusCode: 402, body: """
        { "error": "allowance_exhausted", "tier": "pro", "remainingCredits": 0, "resetsAtMs": 1768435200000, "upgradeTier": "pro_plus" }
        """)
        XCTAssertEqual(refusal?.reason, .allowanceExhausted)
        XCTAssertEqual(refusal?.tier, .pro)
        XCTAssertEqual(refusal?.remainingCredits, 0)
        XCTAssertEqual(refusal?.resetsAtMs, 1_768_435_200_000)
        XCTAssertEqual(refusal?.upgradeTier, .proPlus)
    }

    func testProPlusExhaustedHasNoUpgradeTier() {
        let refusal = AllowanceRefusal.decode(statusCode: 402, body: """
        { "error": "allowance_exhausted", "tier": "pro_plus", "remainingCredits": 0, "resetsAtMs": 1768435200000, "upgradeTier": null }
        """)
        XCTAssertEqual(refusal?.reason, .allowanceExhausted)
        XCTAssertNil(refusal?.upgradeTier)
    }

    func testDecodesReservedAndProRequired() {
        XCTAssertEqual(
            AllowanceRefusal.decode(statusCode: 402, body: #"{ "error": "allowance_reserved", "tier": "pro" }"#)?.reason,
            .allowanceReserved
        )
        // Today's server sends this bare body for a missing subscription.
        XCTAssertEqual(
            AllowanceRefusal.decode(statusCode: 402, body: #"{"error":"pro_required"}"#)?.reason,
            .proRequired
        )
    }

    func testOnlyAKnown402IsARefusal() {
        XCTAssertNil(AllowanceRefusal.decode(statusCode: 403, body: #"{"error":"pro_required"}"#))
        XCTAssertNil(AllowanceRefusal.decode(statusCode: 402, body: #"{"error":"something_new"}"#))
        XCTAssertNil(AllowanceRefusal.decode(statusCode: 402, body: "not json"))
        XCTAssertNil(AllowanceRefusal.decode(statusCode: 402, body: ""))
    }

    func testA402ReadsAsASentenceNotAStatusCode() {
        let exhausted = ProxyAPIError.httpError(
            statusCode: 402,
            body: #"{"error":"allowance_exhausted","resetsAtMs":1768435200000}"#
        )
        XCTAssertEqual(exhausted.allowanceRefusal?.reason, .allowanceExhausted)
        XCTAssertFalse(exhausted.localizedDescription.contains("402"))
        XCTAssertTrue(exhausted.localizedDescription.hasPrefix("No AI credits are available."))

        let proRequired = ProxyAPIError.httpError(statusCode: 402, body: #"{"error":"pro_required"}"#)
        XCTAssertEqual(proRequired.localizedDescription, "This needs an Argo Pro subscription.")

        // Anything else keeps the existing wording.
        let other = ProxyAPIError.httpError(statusCode: 500, body: "")
        XCTAssertNil(other.allowanceRefusal)
        XCTAssertEqual(other.localizedDescription, "The server returned an error (500).")
    }

    func testThePausedErrorIsAQuietReserveRefusal() {
        XCTAssertEqual(ProxyAPIError.automaticProcessingPaused.allowanceRefusal?.reason, .allowanceReserved)
    }

    // MARK: - Tier on the entitlement

    func testIsProStaysTrueForBothTiers() {
        XCTAssertEqual(RevenueCatSubscriptionService.tier(proActive: false, proPlusActive: false), .free)
        XCTAssertEqual(RevenueCatSubscriptionService.tier(proActive: true, proPlusActive: false), .pro)
        XCTAssertEqual(RevenueCatSubscriptionService.tier(proActive: true, proPlusActive: true), .proPlus)
        // A Max entitlement alone still reads as Max.
        XCTAssertEqual(RevenueCatSubscriptionService.tier(proActive: false, proPlusActive: true), .proPlus)

        XCTAssertEqual(Entitlement(isPro: true).tier, .pro)
        XCTAssertEqual(Entitlement(isPro: false).tier, .free)
        let plus = Entitlement(isPro: true, tier: .proPlus)
        XCTAssertTrue(plus.isPro)
        XCTAssertEqual(plus.tier, .proPlus)
    }

    func testAnEntitlementStoredBeforeTiersStillDecodes() throws {
        let stored = #"{ "isPro": true, "updatedAt": 0, "store": "app_store" }"#
        let entitlement = try JSONDecoder().decode(Entitlement.self, from: Data(stored.utf8))
        XCTAssertTrue(entitlement.isPro)
        XCTAssertEqual(entitlement.tier, .pro)

        let roundTrip = try JSONDecoder().decode(
            Entitlement.self,
            from: JSONEncoder().encode(Entitlement(isPro: true, tier: .proPlus))
        )
        XCTAssertEqual(roundTrip.tier, .proPlus)
    }

    func testProPlusProductsAreOrderedAndFiltered() {
        let yearly = SubscriptionProduct(id: ProPlusCatalog.yearlyProductId, localizedPrice: "$0.00", period: .yearly)
        let monthly = SubscriptionProduct(id: ProPlusCatalog.monthlyProductId, localizedPrice: "$0.00", period: .monthly)
        let other = SubscriptionProduct(id: "com.example.other", localizedPrice: "$0.00", period: .other)
        XCTAssertEqual(RevenueCatSubscriptionService.ordered([yearly, other, monthly]), [monthly])
        XCTAssertEqual(RevenueCatSubscriptionService.ordered([other]), [])
        XCTAssertEqual(monthly.priceLabel, "$0.00 a month")
        XCTAssertEqual(yearly.priceLabel, "$0.00 a year")
    }

    func testCopyUsesTheCatalogBeforeTheFallback() {
        XCTAssertEqual(ProPlusCatalog.allowanceCredits(for: .proPlus, allowance: nil), 2200)
        let catalog = Allowance(tier: .pro, catalog: ["pro_plus": .init(allowanceCredits: 7500)])
        XCTAssertEqual(ProPlusCatalog.allowanceCredits(for: .proPlus, allowance: catalog), 7500)
        // A tier the catalog does not list falls back.
        XCTAssertEqual(ProPlusCatalog.allowanceCredits(for: .pro, allowance: catalog), 600)
    }
}
