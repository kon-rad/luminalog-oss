import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - HexColor

/// An sRGB colour parsed from a `#RRGGBB` string. Parsing is strict: any other
/// shape throws, which makes the whole theme fail to decode.
struct HexColor: Codable, Equatable, Hashable {
    let red: Double
    let green: Double
    let blue: Double

    init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    /// Returns nil unless `hex` is exactly `#` followed by six hex digits.
    init?(hex: String) {
        guard hex.count == 7, hex.hasPrefix("#") else { return nil }
        let digits = hex.dropFirst()
        guard digits.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              let value = UInt32(digits, radix: 16) else { return nil }
        self.init(
            red: Double((value >> 16) & 0xFF) / 255.0,
            green: Double((value >> 8) & 0xFF) / 255.0,
            blue: Double(value & 0xFF) / 255.0
        )
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let parsed = HexColor(hex: raw) else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "Malformed hex colour: \(raw)")
        }
        self = parsed
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(hexString)
    }

    var hexString: String {
        func byte(_ v: Double) -> Int { Int((v * 255.0).rounded()) }
        return String(format: "#%02X%02X%02X", byte(red), byte(green), byte(blue))
    }

    var color: Color { Color(.sRGB, red: red, green: green, blue: blue, opacity: 1) }
    #if canImport(UIKit)
    var uiColor: UIColor { UIColor(red: red, green: green, blue: blue, alpha: 1) }
    #endif

    /// WCAG 2.x relative luminance.
    var relativeLuminance: Double {
        func linear(_ c: Double) -> Double {
            c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// WCAG 2.x contrast ratio between two colours (1...21).
    static func contrast(_ a: HexColor, _ b: HexColor) -> Double {
        let la = a.relativeLuminance, lb = b.relativeLuminance
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    /// Hue-rotated copy, used to derive the entry-type tints from the accent.
    func rotatingHue(byDegrees degrees: Double) -> HexColor {
        let maxC = max(red, green, blue)
        let minC = min(red, green, blue)
        let delta = maxC - minC
        let brightness = maxC
        let saturation = maxC == 0 ? 0 : delta / maxC
        var hue: Double = 0
        if delta != 0 {
            if maxC == red {
                hue = ((green - blue) / delta).truncatingRemainder(dividingBy: 6)
            } else if maxC == green {
                hue = ((blue - red) / delta) + 2
            } else {
                hue = ((red - green) / delta) + 4
            }
            hue /= 6
            if hue < 0 { hue += 1 }
        }
        var shifted = (hue + degrees / 360.0).truncatingRemainder(dividingBy: 1)
        if shifted < 0 { shifted += 1 }

        let h6 = shifted * 6
        let sector = Int(floor(h6)) % 6
        let f = h6 - floor(h6)
        let p = brightness * (1 - saturation)
        let q = brightness * (1 - f * saturation)
        let t = brightness * (1 - (1 - f) * saturation)
        switch sector {
        case 0: return HexColor(red: brightness, green: t, blue: p)
        case 1: return HexColor(red: q, green: brightness, blue: p)
        case 2: return HexColor(red: p, green: brightness, blue: t)
        case 3: return HexColor(red: p, green: q, blue: brightness)
        case 4: return HexColor(red: t, green: p, blue: brightness)
        default: return HexColor(red: brightness, green: p, blue: q)
        }
    }
}

// MARK: - ThemeColors

/// Every colour token a theme supplies (spec section 3.1). The type tints are
/// optional overrides; when absent they derive from `accent`.
struct ThemeColors: Codable, Equatable {
    let background: HexColor
    let backgroundElevated: HexColor
    let card: HexColor
    let line: HexColor
    let textPrimary: HexColor
    let textSecondary: HexColor
    let textTertiary: HexColor
    let accent: HexColor
    let accentText: HexColor
    let accentTint: HexColor
    let onAccent: HexColor
    let danger: HexColor
    let record: HexColor
    let onRecord: HexColor
    let gold: HexColor
    let onGold: HexColor
    let plate: HexColor
    let tintVoiceOverride: HexColor?
    let tintVideoOverride: HexColor?
    let tintImageOverride: HexColor?

    private enum CodingKeys: String, CodingKey {
        case background, backgroundElevated, card, line, textPrimary, textSecondary
        case textTertiary, accent, accentText, accentTint, onAccent, danger, record, onRecord, gold, onGold, plate
        case tintVoiceOverride = "tintVoice"
        case tintVideoOverride = "tintVideo"
        case tintImageOverride = "tintImage"
    }

    /// Text entries use the accent itself.
    var tintText: HexColor { accent }
    /// Voice: accent hue rotated towards rose.
    var tintVoice: HexColor { tintVoiceOverride ?? accent.rotatingHue(byDegrees: -25) }
    /// Video: accent hue rotated towards plum.
    var tintVideo: HexColor { tintVideoOverride ?? accent.rotatingHue(byDegrees: -120) }
    /// Image: accent hue rotated towards olive.
    var tintImage: HexColor { tintImageOverride ?? accent.rotatingHue(byDegrees: 115) }
}

// MARK: - ThemeDefinition

/// One theme, matching the JSON files in `Resources/Themes/`.
struct ThemeDefinition: Codable, Equatable, Identifiable {
    let id: String
    let name: String
    let version: Int
    let isDark: Bool
    let colors: ThemeColors

    /// Decodes and validates a theme. Any missing or malformed key throws, so a
    /// partly valid theme is never used.
    static func decode(from data: Data) throws -> ThemeDefinition {
        let theme = try JSONDecoder().decode(ThemeDefinition.self, from: data)
        guard !theme.id.isEmpty, !theme.name.isEmpty else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: [], debugDescription: "Empty theme id or name"))
        }
        return theme
    }
}

// MARK: - Call controls

extension ThemeColors {
    /// A visible control boundary on both its card fill and the screen canvas.
    /// Decorative `line` is intentionally too subtle for interactive controls.
    var callControlOutline: HexColor { textSecondary }

    /// Voice-picker actions sit on cards, not only on the screen background.
    var callActionText: HexColor {
        HexColor.contrast(accentText, card) >= 4.5 && HexColor.contrast(accentText, background) >= 4.5
            ? accentText : textPrimary
    }

    var callErrorText: HexColor {
        HexColor.contrast(danger, card) >= 4.5 && HexColor.contrast(danger, background) >= 4.5
            ? danger : textPrimary
    }
}
