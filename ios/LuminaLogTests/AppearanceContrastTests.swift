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

    func testRecordTokensAreLegibleAndDistinctInEveryTheme() {
        for theme in ThemeCatalog.shared.all {
            let c = theme.colors
            XCTAssertGreaterThanOrEqual(HexColor.contrast(c.record, c.background), 3.0,
                                        "\(theme.id): record on background")
            XCTAssertGreaterThanOrEqual(HexColor.contrast(c.record, c.card), 3.0,
                                        "\(theme.id): record on card")
            XCTAssertGreaterThanOrEqual(HexColor.contrast(c.onRecord, c.record), minimum,
                                        "\(theme.id): onRecord on record")
            XCTAssertNotEqual(c.record, c.accent, "\(theme.id): record must differ from accent")
        }
    }
    func testCallControlsAcrossEveryTheme() {
        XCTAssertEqual(ThemeCatalog.shared.all.count, 10)
        for theme in ThemeCatalog.shared.all {
            let c = theme.colors
            let textPairs: [(String, HexColor, HexColor)] = [
                ("inactive control", c.textPrimary, c.card),
                ("cancel and picker caption", c.textSecondary, c.card),
                ("selected control", c.onAccent, c.accent),
                ("hang up", c.onRecord, c.record),
                ("voice picker action", c.callActionText, c.card),
                ("voice picker Done", c.callActionText, c.background),
                ("voice picker error", c.callErrorText, c.card),
                ("call error", c.callErrorText, c.background),
                ("assistant transcript", c.textPrimary, c.card),
                ("user transcript", c.textPrimary, c.accentTint),
            ]
            for (name, foreground, background) in textPairs {
                XCTAssertGreaterThanOrEqual(HexColor.contrast(foreground, background), 4.5,
                                            "\(theme.id): \(name)")
            }
            let boundaries: [(String, HexColor, HexColor)] = [
                ("outline on canvas", c.callControlOutline, c.background),
                ("outline on fill", c.callControlOutline, c.card),
                ("selected fill", c.accent, c.background),
                ("hang-up fill", c.record, c.background),
            ]
            for (name, foreground, background) in boundaries {
                XCTAssertGreaterThanOrEqual(HexColor.contrast(foreground, background), 3,
                                            "\(theme.id): \(name)")
            }
        }
    }

}
