import Foundation
import Observation
import UIKit

/// Gap density. Scales `Spacing` and card padding; never the text.
enum AppearanceDensity: String, CaseIterable, Identifiable {
    case compact, `default`, comfortable

    var id: String { rawValue }

    var label: String {
        switch self {
        case .compact: return "Compact"
        case .default: return "Default"
        case .comfortable: return "Comfortable"
        }
    }

    /// Multiplier for the `Spacing` scale (spec 3.4).
    var spacingFactor: CGFloat {
        switch self {
        case .compact: return 0.85
        case .default: return 1.0
        case .comfortable: return 1.3
        }
    }

    /// Card padding vertical, horizontal, gap between cards, screen margin (points).
    var cardMetrics: (v: CGFloat, h: CGFloat, gap: CGFloat, margin: CGFloat) {
        switch self {
        case .compact: return (8, 10, 6, 10)
        case .default: return (10, 12, 8, 12)
        case .comfortable: return (14, 16, 12, 16)
        }
    }
}

/// Corner roundness. Drives `CornerRadius` (spec 3.4).
enum AppearanceCorners: String, CaseIterable, Identifiable {
    case square, `default`, soft

    var id: String { rawValue }

    var label: String {
        switch self {
        case .square: return "Square"
        case .default: return "Default"
        case .soft: return "Soft"
        }
    }

    /// small (chips, fields), medium (buttons), large (cards), xLarge (sheets).
    var radii: (small: CGFloat, medium: CGFloat, large: CGFloat, xLarge: CGFloat) {
        switch self {
        case .square: return (2, 4, 4, 6)
        case .default: return (6, 8, 8, 12)
        case .soft: return (10, 14, 16, 20)
        }
    }
}

/// The single source of truth for the app's look. `@Observable`, so any SwiftUI
/// body that reads a colour, spacing or radius token re-evaluates when a setting
/// changes. Settings persist in UserDefaults under `ll-` keys.
@Observable
final class AppearanceStore {

    static let shared = AppearanceStore()

    // MARK: Keys

    enum Keys {
        static let themeId = "ll-appearance-theme-id"
        static let followSystem = "ll-appearance-follow-system"
        static let lightThemeId = "ll-appearance-light-theme-id"
        static let darkThemeId = "ll-appearance-dark-theme-id"
        static let density = "ll-appearance-density"
        static let corners = "ll-appearance-corners"
        static let textStep = "ll-appearance-text-step"
        static let migrated = "ll-appearance-migrated-v1"
    }

    static let defaultLightThemeId = "paper"
    static let defaultDarkThemeId = "ink"
    static let textStepRange = 1...5
    static let defaultTextStep = 3

    /// Text scale per step (spec 3.5).
    static let textScales: [CGFloat] = [0.90, 0.95, 1.00, 1.12, 1.25]
    /// Spacing scale per step (spec 3.5).
    static let spacingScales: [CGFloat] = [0.94, 0.97, 1.00, 1.07, 1.15]

    // MARK: State

    /// The chosen theme when not following the system.
    var themeId: String { didSet { defaults.set(themeId, forKey: Keys.themeId) } }
    /// When true the light or dark slot is picked from the system appearance.
    var followSystem: Bool { didSet { defaults.set(followSystem, forKey: Keys.followSystem) } }
    var lightThemeId: String { didSet { defaults.set(lightThemeId, forKey: Keys.lightThemeId) } }
    var darkThemeId: String { didSet { defaults.set(darkThemeId, forKey: Keys.darkThemeId) } }
    var density: AppearanceDensity { didSet { defaults.set(density.rawValue, forKey: Keys.density) } }
    var corners: AppearanceCorners { didSet { defaults.set(corners.rawValue, forKey: Keys.corners) } }
    /// 1...5, default 3. Out-of-range values are clamped.
    var textStep: Int {
        didSet {
            let clamped = min(max(textStep, Self.textStepRange.lowerBound), Self.textStepRange.upperBound)
            if clamped != textStep { textStep = clamped; return }
            defaults.set(textStep, forKey: Keys.textStep)
        }
    }

    /// The current system appearance. Not persisted; the app root keeps it fresh
    /// (see `appearanceRoot()`). Only read while `followSystem` is true.
    var systemIsDark: Bool

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let catalog: ThemeCatalog

    // MARK: Init

    init(defaults: UserDefaults = .standard, catalog: ThemeCatalog = .shared) {
        self.defaults = defaults
        self.catalog = catalog
        AppearanceMigration.runIfNeeded(defaults)

        themeId = defaults.string(forKey: Keys.themeId) ?? ThemeCatalog.fallbackId
        followSystem = defaults.object(forKey: Keys.followSystem) as? Bool ?? true
        lightThemeId = defaults.string(forKey: Keys.lightThemeId) ?? Self.defaultLightThemeId
        darkThemeId = defaults.string(forKey: Keys.darkThemeId) ?? Self.defaultDarkThemeId
        density = defaults.string(forKey: Keys.density).flatMap(AppearanceDensity.init(rawValue:)) ?? .default
        corners = defaults.string(forKey: Keys.corners).flatMap(AppearanceCorners.init(rawValue:)) ?? .default
        let storedStep = defaults.object(forKey: Keys.textStep) as? Int ?? Self.defaultTextStep
        textStep = min(max(storedStep, Self.textStepRange.lowerBound), Self.textStepRange.upperBound)
        systemIsDark = Self.currentSystemIsDark()
    }

    // MARK: Derived

    /// The theme in force. A corrupt id falls back to Paper (or Ink in the dark slot).
    var activeTheme: ThemeDefinition {
        if followSystem {
            return systemIsDark
                ? resolved(darkThemeId, fallback: Self.defaultDarkThemeId)
                : resolved(lightThemeId, fallback: Self.defaultLightThemeId)
        }
        return catalog.theme(id: themeId)
    }

    /// Text scale for the current step (0.90 ... 1.25).
    var textScale: CGFloat { Self.textScales[textStep - 1] }

    /// Spacing scale for the current step (0.94 ... 1.15).
    var spacingScale: CGFloat { Self.spacingScales[textStep - 1] }

    /// Density factor times the text step's spacing scale; applied to `Spacing`.
    var spacingMultiplier: CGFloat { density.spacingFactor * spacingScale }

    /// Restores every setting to the Argo defaults.
    func resetToDefaults() {
        themeId = ThemeCatalog.fallbackId
        followSystem = true
        lightThemeId = Self.defaultLightThemeId
        darkThemeId = Self.defaultDarkThemeId
        density = .default
        corners = .default
        textStep = Self.defaultTextStep
    }

    /// Re-reads the system appearance from the screen traits.
    func refreshSystemAppearance() {
        systemIsDark = Self.currentSystemIsDark()
    }

    private func resolved(_ id: String, fallback fallbackId: String) -> ThemeDefinition {
        catalog.contains(id: id) ? catalog.theme(id: id) : catalog.theme(id: fallbackId)
    }

    private static func currentSystemIsDark() -> Bool {
        #if os(visionOS)
        UITraitCollection.current.userInterfaceStyle == .dark
        #else
        UIScreen.main.traitCollection.userInterfaceStyle == .dark
        #endif
    }
}
