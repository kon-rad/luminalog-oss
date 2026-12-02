import XCTest
@testable import LuminaLog

final class AppearanceSettingsTests: XCTestCase {

    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suite = "AppearanceSettingsTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testResetRestoresArgoDefaults() {
        let store = AppearanceStore(defaults: defaults)
        store.followSystem = false
        store.themeId = "midnight"
        store.lightThemeId = "slate"
        store.darkThemeId = "dusk"
        store.density = .comfortable
        store.corners = .soft
        store.textStep = 5

        store.resetToDefaults()

        XCTAssertTrue(store.followSystem)
        XCTAssertEqual(store.themeId, "paper")
        XCTAssertEqual(store.lightThemeId, "paper")
        XCTAssertEqual(store.darkThemeId, "ink")
        XCTAssertEqual(store.density, .default)
        XCTAssertEqual(store.corners, .default)
        XCTAssertEqual(store.textStep, 3)
    }

    func testSelectingThemeChangesActiveTheme() {
        let store = AppearanceStore(defaults: defaults)
        store.followSystem = false
        store.themeId = "forest"
        XCTAssertEqual(store.activeTheme.id, "forest")
        store.themeId = "mono"
        XCTAssertEqual(store.activeTheme.id, "mono")
    }

    func testThemePickerFiltersCoverBothSlots() {
        let all = ThemeCatalog.shared.all
        XCTAssertFalse(all.filter { !$0.isDark }.isEmpty)
        XCTAssertFalse(all.filter { $0.isDark }.isEmpty)
    }
}
