import Foundation

/// Silent one-time upgrade from the old three-way `ThemeMode` setting
/// (`ll-theme-mode`) and the older `ll-force-dark` boolean to the appearance store.
///
/// - `dark`  becomes the Ink theme, not following the system.
/// - `light` becomes the Paper theme, not following the system.
/// - `system` (or nothing stored, the old default) follows the system with Paper and Ink.
///
/// Runs once: a flag key records completion, so a second run changes nothing.
enum AppearanceMigration {

    private static let legacyForceDarkKey = "ll-force-dark"

    static func runIfNeeded(_ defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: AppearanceStore.Keys.migrated) else { return }

        let mode: ThemeMode
        if let raw = defaults.string(forKey: ThemeMode.storageKey), let known = ThemeMode(rawValue: raw) {
            mode = known
        } else if defaults.object(forKey: legacyForceDarkKey) != nil {
            mode = defaults.bool(forKey: legacyForceDarkKey) ? .dark : .system
        } else {
            mode = .system
        }

        // Only write theme keys when the user has not already set them.
        if defaults.object(forKey: AppearanceStore.Keys.followSystem) == nil {
            write(mode, to: defaults)
        }
        defaults.removeObject(forKey: legacyForceDarkKey)
        defaults.set(true, forKey: AppearanceStore.Keys.migrated)
    }

    private static func write(_ mode: ThemeMode, to defaults: UserDefaults) {
        let keys = AppearanceStore.Keys.self
        defaults.set(AppearanceStore.defaultLightThemeId, forKey: keys.lightThemeId)
        defaults.set(AppearanceStore.defaultDarkThemeId, forKey: keys.darkThemeId)
        switch mode {
        case .dark:
            defaults.set(false, forKey: keys.followSystem)
            defaults.set(AppearanceStore.defaultDarkThemeId, forKey: keys.themeId)
        case .light:
            defaults.set(false, forKey: keys.followSystem)
            defaults.set(AppearanceStore.defaultLightThemeId, forKey: keys.themeId)
        case .system:
            defaults.set(true, forKey: keys.followSystem)
            defaults.set(AppearanceStore.defaultLightThemeId, forKey: keys.themeId)
        }
    }
}

extension AppearanceStore {

    /// The old three-way mode implied by the current settings. Used by the legacy
    /// Settings picker until the new Appearance screen replaces it.
    var legacyMode: ThemeMode {
        followSystem ? .system : (activeTheme.isDark ? .dark : .light)
    }

    /// Writes an old-style mode choice through to the store.
    func applyLegacyMode(_ mode: ThemeMode) {
        switch mode {
        case .system:
            followSystem = true
        case .light:
            followSystem = false
            themeId = lightThemeId
        case .dark:
            followSystem = false
            themeId = darkThemeId
        }
    }
}
