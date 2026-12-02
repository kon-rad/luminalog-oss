import XCTest
@testable import LuminaLog

final class AppearanceContrastTests: XCTestCase {

    private let minimum = 4.5

    func testContrastMath() {
        let black = HexColor(hex: "#000000")!, white = HexColor(hex: "#FFFFFF")!
        XCTAssertEqual(HexColor.contrast(black, white), 21.0, accuracy: 0.01)
        XCTAssertEqual(HexColor.contrast(white, white), 1.0, accuracy: 0.001)
    }

    func testEveryBundledThemeMeetsContrastRules() {
        XCTAssertEqual(ThemeCatalog.shared.all.count, 10)
        for theme in ThemeCatalog.shared.all {
            let c = theme.colors
            let checks: [(String, Double)] = [
                ("onAccent on accent", HexColor.contrast(c.onAccent, c.accent)),
                ("textPrimary on background", HexColor.contrast(c.textPrimary, c.background)),
                ("textSecondary on background", HexColor.contrast(c.textSecondary, c.background)),
                ("accentText on background", HexColor.contrast(c.accentText, c.background)),
                ("onGold on gold", HexColor.contrast(c.onGold, c.gold)),
            ]
            for (name, ratio) in checks {
                XCTAssertGreaterThanOrEqual(ratio, minimum, "\(theme.id): \(name) is \(ratio)")
            }
        }
    }
}
