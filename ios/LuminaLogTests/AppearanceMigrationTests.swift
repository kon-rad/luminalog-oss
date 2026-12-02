import XCTest
@testable import LuminaLog

final class AppearanceMigrationTests: XCTestCase {

    private var suite = ""
    private var defaults: UserDefaults!
    private typealias K = AppearanceStore.Keys

    override func setUp() {
        super.setUp()
        suite = "AppearanceMigrationTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testDarkBecomesInk() {
        defaults.set("dark", forKey: ThemeMode.storageKey)
        AppearanceMigration.runIfNeeded(defaults)
        let store = AppearanceStore(defaults: defaults)
        XCTAssertFalse(store.followSystem)
        XCTAssertEqual(store.themeId, "ink")
        XCTAssertEqual(store.activeTheme.id, "ink")
    }

    func testLightBecomesPaper() {
        defaults.set("light", forKey: ThemeMode.storageKey)
        let store = AppearanceStore(defaults: defaults)
        XCTAssertFalse(store.followSystem)
        XCTAssertEqual(store.activeTheme.id, "paper")
    }

    func testSystemBecomesFollowSystem() {
        defaults.set("system", forKey: ThemeMode.storageKey)
        let store = AppearanceStore(defaults: defaults)
        XCTAssertTrue(store.followSystem)
        XCTAssertEqual(store.lightThemeId, "paper")
        XCTAssertEqual(store.darkThemeId, "ink")
    }

    func testLegacyForceDarkBecomesInk() {
        defaults.set(true, forKey: "ll-force-dark")
        AppearanceMigration.runIfNeeded(defaults)
        XCTAssertEqual(defaults.string(forKey: K.themeId), "ink")
        XCTAssertEqual(defaults.bool(forKey: K.followSystem), false)
        XCTAssertNil(defaults.object(forKey: "ll-force-dark"))
    }

    func testFreshInstallFollowsSystem() {
        let store = AppearanceStore(defaults: defaults)
        XCTAssertTrue(store.followSystem)
    }

    func testIdempotent() {
        defaults.set("dark", forKey: ThemeMode.storageKey)
        AppearanceMigration.runIfNeeded(defaults)
        // The user then picks Slate; a second run must not undo it.
        defaults.set("slate", forKey: K.themeId)
        defaults.set("light", forKey: ThemeMode.storageKey)
        AppearanceMigration.runIfNeeded(defaults)
        XCTAssertEqual(defaults.string(forKey: K.themeId), "slate")
        XCTAssertEqual(defaults.bool(forKey: K.migrated), true)
    }
}
