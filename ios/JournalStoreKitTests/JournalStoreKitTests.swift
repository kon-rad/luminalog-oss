import StoreKit
import StoreKitTest
import XCTest


@MainActor
final class JournalStoreKitTests: XCTestCase {
    func testMonthlyPlansAndRepeatPacks() async throws {
        let session = try SKTestSession(configurationFileNamed: "JournalLocal")
        session.resetToDefaultState()
        session.clearTransactions()
        session.disableDialogs = true
        defer {
            session.clearTransactions()
            session.resetToDefaultState()
        }

        let pro = "com.luminalog.pro.monthly.v2"
        let maxID = "com.luminalog.max.monthly"
        let small = "com.luminalog.ai.300"
        let large = "com.luminalog.ai.1000"
        let cents = [pro: 899, maxID: 2499, small: 499, large: 1499]
        let products = try await Product.products(for: Array(cents.keys))
        XCTAssertEqual(Set(products.map(\.id)), Set(cents.keys))
        for product in products {
            XCTAssertEqual(product.price * 100, Decimal(try XCTUnwrap(cents[product.id])))
            if product.id == pro || product.id == maxID {
                XCTAssertEqual(product.type, .autoRenewable)
                XCTAssertEqual(product.subscription?.subscriptionPeriod.unit, .month)
                XCTAssertEqual(product.subscription?.subscriptionPeriod.value, 1)
            } else {
                XCTAssertEqual(product.type, .consumable)
            }
        }
        let first = try await session.buyProduct(identifier: pro)
        XCTAssertEqual(first.environment, .xcode)
        XCTAssertEqual(first.productID, pro)
        await first.finish()
        try session.forceRenewalOfSubscription(productIdentifier: pro)
        XCTAssertGreaterThanOrEqual(session.allTransactions().filter { $0.productIdentifier == pro }.count, 2)
        let upgraded = try await session.buyProduct(identifier: maxID)
        XCTAssertEqual(upgraded.productID, maxID)
        await upgraded.finish()
        var ids = Set<UInt64>()
        for sku in [small, small, large, large] {
            let purchase = try await session.buyProduct(identifier: sku)
            XCTAssertEqual(purchase.environment, .xcode)
            XCTAssertEqual(purchase.productID, sku)
            XCTAssertTrue(ids.insert(purchase.id).inserted)
            await purchase.finish()
        }
        XCTAssertEqual(ids.count, 4)
        try session.expireSubscription(productIdentifier: maxID)
        // Expiration may reach StoreKit's entitlement cache after the session returns.
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline {
            if await StoreKit.Transaction.currentEntitlement(for: maxID) == nil { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTFail("Max remained active after expiration")
    }
}
