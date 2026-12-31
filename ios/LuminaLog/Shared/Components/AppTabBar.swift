import SwiftUI
import UIKit

// MARK: - Tabs

/// The five selectable tabs. The raised "+" is an action, not a tab.
enum AppTab: String, CaseIterable, Identifiable {
    case home
    case journal
    case chats
    case art
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: return "Home"
        case .journal: return "Journal"
        case .chats: return "Chats"
        case .art: return "Art"
        case .settings: return "Menu"
        }
    }

    var systemImage: String {
        switch self {
        case .home: return "house"
        case .journal: return "book"
        case .chats: return "bubble.left.and.bubble.right"
        case .art: return "paintpalette"
        case .settings: return "line.3.horizontal"
        }
    }
}

// MARK: - Tab bar

/// Custom bottom navigation bar (design §1): five tabs plus a raised
/// circular "+" create button whose center sits on the bar's top edge.
struct AppTabBar: View {

    @Binding var selectedTab: AppTab
    @State private var labelDrop: CGFloat = 0
    var onCreateTapped: () -> Void
    /// Called on every tab tap, including a tap on the tab already showing.
    var onTabTapped: (AppTab) -> Void = { _ in }

    /// Height of the bar's content area (above the home-indicator inset).
    static let barHeight: CGFloat = 50
    /// Diameter of the raised create button.
    static let createButtonSize: CGFloat = 64

    /// Bottom padding scroll views on tab-bar screens should add so content
    /// fully clears both the bar and the raised "+" button above it.
    /// Accounts for the full bar height (in case safeAreaInset doesn't
    /// propagate through NavigationStack) plus the ring's upward overhang.
    static let scrollBottomPadding: CGFloat = barHeight + (createButtonSize + 8) / 2 + 4

    var body: some View {
        HStack(spacing: 0) {
            tabButton(.home)
            tabButton(.journal)
            createButton
            tabButton(.chats)
            tabButton(.art)
            tabButton(.settings)
        }
        .frame(maxWidth: 600, minHeight: Self.barHeight, maxHeight: Self.barHeight)
        .frame(maxWidth: .infinity)
        .background(alignment: .top) {
            barBackground
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isTabBar)
    }

    // MARK: Pieces

    private var barBackground: some View {
        Rectangle()
            .fill(Color.appBackground.opacity(0.94))
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(Color.line)
                    .frame(height: 1)
            }
            // Use only the extra background below the bar, leaving room for the home indicator.
            .onGeometryChange(for: CGFloat.self) { geometry in
                min(8, max(0, geometry.size.height - Self.barHeight - 16))
            } action: { labelDrop = $0 }
            .ignoresSafeArea(edges: .bottom)
    }

    private func tabLabel(_ tab: AppTab, isSelected: Bool) -> some View {
        VStack(spacing: Spacing.xs) {
            Image(systemName: tab.systemImage)
                .font(.system(size: 22, weight: isSelected ? .semibold : .regular))
                .symbolVariant(isSelected ? .fill : .none)
                .frame(height: 24)
            Text(tab.title)
                .font(.system(size: 10, weight: isSelected ? .semibold : .regular))
        }
        .foregroundStyle(isSelected ? Color.accentText : Color.textSecondary)
        .frame(maxWidth: .infinity, minHeight: 44)
        .offset(y: labelDrop)
        .frame(height: Self.barHeight, alignment: .bottom)
        .contentShape(Rectangle())
    }

    private func tabButton(_ tab: AppTab) -> some View {
        let isSelected = selectedTab == tab
        return Button {
            selectedTab = tab
            onTabTapped(tab)
        } label: {
            tabLabel(tab, isSelected: isSelected)
        }
        .argoPlainButton()
        .accessibilityLabel(tab.title)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .accessibilityShowsLargeContentViewer {
            Label(tab.title, systemImage: tab.systemImage)
        }
    }

    /// Raised circular "+" — vertically offset so its center sits on the
    /// bar's top edge (half the circle rises above the bar).
    private var createButton: some View {
        Button(action: onCreateTapped) {
            ZStack {
                // Background ring in the app background color separates the
                // FAB from the blurred bar below (matches design nav.jsx outline).
                RoundedRectangle(cornerRadius: CornerRadius.xLarge, style: .continuous)
                    .fill(Color.appBackground)
                    .frame(width: Self.createButtonSize + 8, height: Self.createButtonSize + 8)

                RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous)
                    .fill(Color.accentWarm)
                    .frame(width: Self.createButtonSize, height: Self.createButtonSize)

                Image(systemName: "plus")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(Color.onAccent)
            }
            .contentShape(RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous))
        }
        .argoPlainButton(RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous))
        .frame(maxWidth: .infinity)
        .offset(y: -Self.barHeight / 2)
        .accessibilityLabel("Create journal entry")
        .accessibilityShowsLargeContentViewer {
            Label("Create journal entry", systemImage: "plus")
        }
    }
}

// MARK: - Keyboard observation

/// Tracks keyboard visibility so the tab bar can hide while typing.
struct KeyboardVisibilityModifier: ViewModifier {

    @Binding var isKeyboardVisible: Bool

    func body(content: Content) -> some View {
        content
            .onReceive(
                NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)
            ) { _ in
                withAnimation(.easeOut(duration: 0.2)) { isKeyboardVisible = true }
            }
            .onReceive(
                NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)
            ) { _ in
                withAnimation(.easeOut(duration: 0.2)) { isKeyboardVisible = false }
            }
    }
}

extension View {
    /// Binds keyboard visibility to the given state.
    func observingKeyboard(isVisible: Binding<Bool>) -> some View {
        modifier(KeyboardVisibilityModifier(isKeyboardVisible: isVisible))
    }
}

// MARK: - Previews

#Preview("Light") {
    StatefulTabBarPreview()
}

#Preview("Dark") {
    StatefulTabBarPreview()
        .preferredColorScheme(.dark)
}

private struct StatefulTabBarPreview: View {
    @State private var tab: AppTab = .home

    var body: some View {
        ZStack {
            Color.appBackground.ignoresSafeArea()
            Text("Selected: \(tab.title)")
                .font(.uiBody)
                .foregroundStyle(Color.textSecondary)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            AppTabBar(selectedTab: $tab, onCreateTapped: {})
        }
    }
}

// MARK: - Return to a tab's first page

private struct TabResetTokenKey: EnvironmentKey {
    static let defaultValue = 0
}

extension EnvironmentValues {
    /// Changes each time the user taps this tab's icon. A tab's root view clears
    /// its navigation path when it changes, so the icon always opens the first page.
    var tabResetToken: Int {
        get { self[TabResetTokenKey.self] }
        set { self[TabResetTokenKey.self] = newValue }
    }
}
