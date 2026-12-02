import Foundation

/// The bundled themes. Loaded once from `Resources/Themes/*.json`.
final class ThemeCatalog {

    static let shared = ThemeCatalog()

    /// Id of the theme used whenever a stored id is unknown or a file is bad.
    static let fallbackId = "paper"

    /// Display order. The loader reads exactly these files.
    static let bundledIds = ["paper", "ink", "slate", "forest", "midnight", "dusk", "rose", "mono", "solarized-light", "solarized-dark"]

    private final class BundleToken {}

    /// Valid themes in display order. Invalid files are skipped.
    let all: [ThemeDefinition]

    init(bundle: Bundle = Bundle(for: BundleToken.self), ids: [String] = ThemeCatalog.bundledIds) {
        var loaded: [ThemeDefinition] = []
        var seen = Set<String>()
        for id in ids {
            // xcodegen may flatten the folder into the bundle root, so try both.
            let url = bundle.url(forResource: id, withExtension: "json", subdirectory: "Themes")
                ?? bundle.url(forResource: id, withExtension: "json")
            guard let url, let data = try? Data(contentsOf: url),
                  let theme = try? ThemeDefinition.decode(from: data),
                  theme.id == id, seen.insert(theme.id).inserted else { continue }
            loaded.append(theme)
        }
        all = loaded
    }

    /// The theme for `id`, or Paper when the id is unknown.
    func theme(id: String) -> ThemeDefinition {
        all.first { $0.id == id } ?? fallback
    }

    /// True when `id` names a bundled theme.
    func contains(id: String) -> Bool { all.contains { $0.id == id } }

    /// Paper. If even Paper failed to load (a broken bundle), fall back to the first
    /// valid theme; with none at all, a neutral grayscale theme keeps the app usable.
    var fallback: ThemeDefinition {
        all.first { $0.id == Self.fallbackId } ?? all.first ?? Self.emergency
    }

    private static let emergency: ThemeDefinition = {
        let white = HexColor(red: 1, green: 1, blue: 1)
        let black = HexColor(red: 0, green: 0, blue: 0)
        let gray = HexColor(red: 0.4, green: 0.4, blue: 0.4)
        let colors = ThemeColors(
            background: white, backgroundElevated: white, card: white, line: gray,
            textPrimary: black, textSecondary: gray, textTertiary: gray,
            accent: black, accentText: black, accentTint: white, onAccent: white,
            danger: black, record: black, onRecord: white, gold: gray, onGold: white, plate: black,
            tintVoiceOverride: nil, tintVideoOverride: nil, tintImageOverride: nil)
        return ThemeDefinition(id: "emergency", name: "Emergency", version: 1, isDark: false, colors: colors)
    }()
}
