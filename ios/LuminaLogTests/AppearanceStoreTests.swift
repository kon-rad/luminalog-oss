import XCTest
import Observation
import SwiftUI
@testable import LuminaLog

final class AppearanceStoreTests: XCTestCase {

    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suite = "AppearanceStoreTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testDefaults() {
        let store = AppearanceStore(defaults: defaults)
        XCTAssertEqual(store.density, .default)
        XCTAssertEqual(store.corners, .default)
        XCTAssertEqual(store.textStep, 3)
        XCTAssertEqual(store.textScale, 1.0)
        XCTAssertEqual(store.spacingScale, 1.0)
    }

    func testPersistenceAcrossInstances() {
        let store = AppearanceStore(defaults: defaults)
        store.followSystem = false
        store.themeId = "midnight"
        store.lightThemeId = "slate"
        store.darkThemeId = "dusk"
        store.density = .compact
        store.corners = .soft
        store.textStep = 5

        let reloaded = AppearanceStore(defaults: defaults)
        XCTAssertFalse(reloaded.followSystem)
        XCTAssertEqual(reloaded.themeId, "midnight")
        XCTAssertEqual(reloaded.lightThemeId, "slate")
        XCTAssertEqual(reloaded.darkThemeId, "dusk")
        XCTAssertEqual(reloaded.density, .compact)
        XCTAssertEqual(reloaded.corners, .soft)
        XCTAssertEqual(reloaded.textStep, 5)
        XCTAssertEqual(reloaded.activeTheme.id, "midnight")
    }

    func testCorruptThemeIdFallsBackToPaper() {
        defaults.set(false, forKey: AppearanceStore.Keys.followSystem)
        defaults.set("garbage", forKey: AppearanceStore.Keys.themeId)
        let store = AppearanceStore(defaults: defaults)
        XCTAssertEqual(store.activeTheme.id, "paper")
    }

    func testCorruptEnumsAndStepFallBack() {
        defaults.set("huge", forKey: AppearanceStore.Keys.density)
        defaults.set("round", forKey: AppearanceStore.Keys.corners)
        defaults.set(99, forKey: AppearanceStore.Keys.textStep)
        let store = AppearanceStore(defaults: defaults)
        XCTAssertEqual(store.density, .default)
        XCTAssertEqual(store.corners, .default)
        XCTAssertEqual(store.textStep, 5)
        store.textStep = 0
        XCTAssertEqual(store.textStep, 1)
    }

    func testFollowSystemPicksSlot() {
        let store = AppearanceStore(defaults: defaults)
        store.followSystem = true
        store.lightThemeId = "forest"
        store.darkThemeId = "dusk"
        store.systemIsDark = false
        XCTAssertEqual(store.activeTheme.id, "forest")
        store.systemIsDark = true
        XCTAssertEqual(store.activeTheme.id, "dusk")
        store.darkThemeId = "garbage"
        XCTAssertEqual(store.activeTheme.id, "ink")
    }

    func testRadiiPerSetting() {
        let store = AppearanceStore(defaults: defaults)
        let expected: [(AppearanceCorners, [CGFloat])] = [
            (.square, [2, 4, 4, 6]), (.default, [6, 8, 8, 12]), (.soft, [10, 14, 16, 20]),
        ]
        for (corners, radii) in expected {
            store.corners = corners
            XCTAssertEqual(
                [store.corners.radii.small, store.corners.radii.medium,
                 store.corners.radii.large, store.corners.radii.xLarge], radii)
        }
    }

    func testSpacingTokensFollowSharedStore() {
        let store = AppearanceStore.shared
        let saved = (store.density, store.corners, store.textStep)
        defer { (store.density, store.corners, store.textStep) = saved }

        store.textStep = 3
        store.density = .default
        XCTAssertEqual(Spacing.m, 16)
        XCTAssertEqual(Spacing.cardPaddingV, 10)
        XCTAssertEqual(Spacing.cardPaddingH, 12)
        XCTAssertEqual(Spacing.cardGap, 8)
        XCTAssertEqual(Spacing.screenMargin, 12)
        store.density = .compact
        XCTAssertEqual(Spacing.m, 13.5)
        XCTAssertEqual(Spacing.cardPaddingV, 8)
        XCTAssertEqual(Spacing.screenMargin, 10)
        store.density = .comfortable
        XCTAssertEqual(Spacing.m, 21)
        XCTAssertEqual(Spacing.cardGap, 12)
        XCTAssertEqual(Spacing.screenMargin, 16)

        store.density = .default
        store.textStep = 5
        XCTAssertEqual(Spacing.m, 18.5) // 16 * 1.15 = 18.4, rounded to 0.5

        store.corners = .soft
        XCTAssertEqual(CornerRadius.large, 16)
        store.corners = .square
        XCTAssertEqual(CornerRadius.small, 2)
    }

    func testTextScaleTable() {
        let store = AppearanceStore(defaults: defaults)
        let expected: [(Int, CGFloat, CGFloat)] = [
            (1, 0.90, 0.94), (2, 0.95, 0.97), (3, 1.0, 1.0), (4, 1.12, 1.07), (5, 1.25, 1.15),
        ]
        for (step, text, spacing) in expected {
            store.textStep = step
            XCTAssertEqual(store.textScale, text)
            XCTAssertEqual(store.spacingScale, spacing)
        }
    }

    // MARK: Observation

    /// A body that reads a colour token through the static computed property must be
    /// told to re-evaluate when the theme changes. `withObservationTracking` is the
    /// exact mechanism SwiftUI uses to drive body invalidation.
    func testReadingColorTokenTracksThemeChange() {
        let store = AppearanceStore.shared
        let saved = (store.followSystem, store.themeId)
        defer { (store.followSystem, store.themeId) = saved }
        store.followSystem = false
        store.themeId = "paper"

        var fired = 0
        withObservationTracking {
            _ = Color.cardBackground
        } onChange: {
            fired += 1
        }
        store.themeId = "ink"
        XCTAssertEqual(fired, 1, "reading Color.cardBackground did not register the theme dependency")
    }

    func testReadingSpacingAndRadiusTracksSettingChange() {
        let store = AppearanceStore.shared
        let saved = (store.density, store.corners)
        defer { (store.density, store.corners) = saved }

        var spacingFired = 0, radiusFired = 0
        withObservationTracking { _ = Spacing.cardPaddingV } onChange: { spacingFired += 1 }
        store.density = store.density == .compact ? .comfortable : .compact
        XCTAssertEqual(spacingFired, 1)

        withObservationTracking { _ = CornerRadius.large } onChange: { radiusFired += 1 }
        store.corners = store.corners == .soft ? .square : .soft
        XCTAssertEqual(radiusFired, 1)
    }
}
