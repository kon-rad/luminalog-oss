import XCTest
@testable import LuminaLog

final class AppearanceCatalogTests: XCTestCase {

    func testAllBundledThemesDecode() {
        let catalog = ThemeCatalog(bundle: Bundle(for: ThemeCatalog.self))
        XCTAssertEqual(catalog.all.map(\.id), ThemeCatalog.bundledIds)
        XCTAssertEqual(catalog.all.count, 10)
    }

    func testIdsAreUniqueAndPaperExists() {
        let ids = ThemeCatalog.shared.all.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
        XCTAssertTrue(ids.contains("paper"))
        XCTAssertEqual(ThemeCatalog.shared.theme(id: "paper").name, "Paper")
    }

    func testUnknownIdFallsBackToPaper() {
        XCTAssertEqual(ThemeCatalog.shared.theme(id: "no-such-theme").id, "paper")
    }

    func testDarkFlags() {
        let dark = Set(ThemeCatalog.shared.all.filter(\.isDark).map(\.id))
        XCTAssertEqual(dark, ["ink", "midnight", "dusk", "solarized-dark"])
    }

    private func json(accent: String = "#B85A1A", dropKey: String? = nil) -> Data {
        var colors: [String: String] = [
            "background": "#F4F0E9", "backgroundElevated": "#FBF8F3", "card": "#FFFFFF",
            "line": "#E3DCCF", "textPrimary": "#2B2722", "textSecondary": "#655D52",
            "textTertiary": "#8A8173", "accent": accent, "accentText": "#A64F14",
            "accentTint": "#F3E0D0", "onAccent": "#FFFFFF", "danger": "#E5544B", "record": "#C0392B", "onRecord": "#FFFFFF",
            "gold": "#9C7C2A", "onGold": "#FFFFFF", "plate": "#0B0A08",
        ]
        if let dropKey { colors.removeValue(forKey: dropKey) }
        let object: [String: Any] = ["id": "t", "name": "T", "version": 1, "isDark": false, "colors": colors]
        return try! JSONSerialization.data(withJSONObject: object)
    }

    func testValidThemeDecodes() throws {
        XCTAssertEqual(try ThemeDefinition.decode(from: json()).id, "t")
    }

    func testMalformedHexRejectsWholeTheme() {
        for bad in ["B85A1A", "#B85A1", "#GG5A1A", "#B85A1AFF", ""] {
            XCTAssertThrowsError(try ThemeDefinition.decode(from: json(accent: bad)), "accepted \(bad)")
        }
    }

    func testMissingKeyRejectsWholeTheme() {
        XCTAssertThrowsError(try ThemeDefinition.decode(from: json(dropKey: "onAccent")))
    }

    func testGarbageRejected() {
        XCTAssertThrowsError(try ThemeDefinition.decode(from: Data("not json".utf8)))
    }

    func testHexParsing() throws {
        let c = try XCTUnwrap(HexColor(hex: "#FF8000"))
        XCTAssertEqual(c.red, 1, accuracy: 0.001)
        XCTAssertEqual(c.green, 128.0 / 255.0, accuracy: 0.001)
        XCTAssertEqual(c.hexString, "#FF8000")
        XCTAssertNil(HexColor(hex: "FF8000"))
    }

    func testDerivedTintsDifferFromAccentUnlessOverridden() throws {
        let paper = ThemeCatalog.shared.theme(id: "paper").colors
        XCTAssertNotEqual(paper.tintVoice, paper.accent)
        XCTAssertNotEqual(paper.tintVideo, paper.tintImage)
        let mono = ThemeCatalog.shared.theme(id: "mono").colors
        XCTAssertEqual(mono.tintVoice.hexString, "#3A3A3A")
    }
}
