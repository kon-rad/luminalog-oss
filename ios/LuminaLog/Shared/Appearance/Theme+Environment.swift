import SwiftUI
import UIKit
import Observation

// MARK: - Root modifier

/// Applies the appearance store to the app root: the forced colour scheme, the
/// system-appearance sync, the Dynamic Type shift and the UIKit bar appearance.
///
/// Put `.appearanceRoot()` once, at the root of the view tree.
private struct AppearanceRootModifier: ViewModifier {
    var store: AppearanceStore = .shared
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            // nil follows the system; a theme's isDark pins light or dark.
            .preferredColorScheme(store.followSystem ? nil : (store.activeTheme.isDark ? .dark : .light))
            .appearanceTextScale()
            .foregroundStyle(Color.textPrimary) // default text follows the theme
            .onAppear {
                AppearanceUIKitBridge.start()
                store.refreshSystemAppearance()
            }
            .onChange(of: colorScheme) { _, newValue in
                // While following the system the scheme is not overridden, so it
                // mirrors the OS. When pinned it mirrors the theme, so ignore it.
                if store.followSystem { store.systemIsDark = (newValue == .dark) }
            }
            .onChange(of: store.followSystem) { _, following in
                if following { store.refreshSystemAppearance() }
            }
    }
}

extension View {
    /// Root-level hook for the appearance store. See `AppearanceRootModifier`.
    func appearanceRoot() -> some View {
        modifier(AppearanceRootModifier())
    }
}

// MARK: - Text size

private struct AppearanceTextScaleModifier: ViewModifier {
    var store: AppearanceStore = .shared
    @Environment(\.dynamicTypeSize) private var systemSize

    func body(content: Content) -> some View {
        content.dynamicTypeSize(Self.shifted(systemSize, by: Self.offset(forStep: store.textStep)))
    }

    /// Steps 1...5 map to a shift of -2...+2 positions along `DynamicTypeSize`, so
    /// the in-app size multiplies on top of the system size (the shift is applied to
    /// whatever the system size already is, then clamped to the ends).
    static func offset(forStep step: Int) -> Int { step - AppearanceStore.defaultTextStep }

    static func shifted(_ size: DynamicTypeSize, by offset: Int) -> DynamicTypeSize {
        let all = DynamicTypeSize.allCases
        guard let index = all.firstIndex(of: size) else { return size }
        return all[min(max(index + offset, 0), all.count - 1)]
    }
}

extension View {
    /// Applies the in-app Text size on top of system Dynamic Type.
    ///
    /// How it works: system-style fonts (`.body`, `.headline`, every font in
    /// `Theme.swift`) scale with `\.dynamicTypeSize`. This modifier reads the system
    /// size from the environment and shifts it by `textStep - 3` positions (Step 1
    /// two sizes down, Step 5 two sizes up). `appearanceRoot()` already applies it
    /// at the app root. For numeric sizes that must track the same step (icons,
    /// fixed heights) multiply by `AppearanceStore.shared.textScale`, and for
    /// padding use `Spacing`, which already includes the step's spacing scale.
    func appearanceTextScale() -> some View {
        modifier(AppearanceTextScaleModifier())
    }
}

// MARK: - UIKit bridge

/// Keeps `UITabBar` and `UINavigationBar` (which SwiftUI colour reads do not reach)
/// in step with the active theme. Re-arms Observation tracking after every change.
@MainActor
enum AppearanceUIKitBridge {

    private static var started = false

    static func start() {
        guard !started else { return }
        started = true
        apply()
    }

    private static func apply() {
        let store = AppearanceStore.shared
        // Reading the properties inside the tracking block registers them; the
        // handler fires once on the next change, applies and re-arms.
        withObservationTracking {
            configure(with: store.activeTheme)
        } onChange: {
            Task { @MainActor in apply() }
        }
    }

    private static func configure(with theme: ThemeDefinition) {
        let colors = theme.colors
        let line = colors.line.uiColor
        let text = colors.textPrimary.uiColor
        let background = colors.background.uiColor
        let accent = colors.accent.uiColor

        let nav = UINavigationBarAppearance()
        nav.configureWithOpaqueBackground()
        nav.backgroundColor = background
        for item in [nav.buttonAppearance, nav.doneButtonAppearance, nav.backButtonAppearance] {
            item.normal.titleTextAttributes = [.foregroundColor: accent]
        }
        nav.titleTextAttributes = [.foregroundColor: text]
        nav.largeTitleTextAttributes = [.foregroundColor: text]
        nav.shadowColor = line

        let tab = UITabBarAppearance()
        tab.configureWithOpaqueBackground()
        tab.backgroundColor = background
        tab.shadowColor = line

        UINavigationBar.appearance().standardAppearance = nav
        UINavigationBar.appearance().scrollEdgeAppearance = nav
        UITabBar.appearance().standardAppearance = tab
        UITabBar.appearance().scrollEdgeAppearance = tab
        UINavigationBar.appearance().tintColor = accent

        // Bars that already exist keep their old appearance until reassigned.
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                update(window, nav: nav, tab: tab)
            }
        }
    }

    private static func update(_ view: UIView, nav: UINavigationBarAppearance, tab: UITabBarAppearance) {
        if let bar = view as? UINavigationBar {
            bar.standardAppearance = nav
            bar.scrollEdgeAppearance = nav
        } else if let bar = view as? UITabBar {
            bar.standardAppearance = tab
            bar.scrollEdgeAppearance = tab
        }
        for sub in view.subviews { update(sub, nav: nav, tab: tab) }
    }
}
