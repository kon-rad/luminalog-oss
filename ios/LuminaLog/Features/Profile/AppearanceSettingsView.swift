import SwiftUI

/// Appearance screen: text size, theme, density, corners, a live preview and a
/// reset. Every control writes straight to `AppearanceStore`, so the whole app
/// (this screen included) updates the moment a value changes.
struct AppearanceSettingsView: View {

    @Bindable private var store: AppearanceStore
    private let catalog: ThemeCatalog

    init(store: AppearanceStore = .shared, catalog: ThemeCatalog = .shared) {
        self.store = store
        self.catalog = catalog
    }

    private let stepNames = ["Smallest", "Small", "Default", "Large", "Largest"]
    private let columns = [GridItem(.flexible(), spacing: Spacing.s), GridItem(.flexible(), spacing: Spacing.s)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.m) {
                matchSystemCard
                textSizeSection
                themeSection
                densitySection
                cornersSection
                previewSection
                resetButton
            }
            .padding(.horizontal, Spacing.screenMargin)
            .padding(.top, Spacing.s)
            .padding(.bottom, Spacing.xl)
        }
        .background(Color.appBackground.ignoresSafeArea())
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - Match system

    private var matchSystemCard: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Toggle("Match system (light and dark theme)", isOn: $store.followSystem)
                .font(.uiBody)
                .foregroundStyle(Color.textPrimary)
                .tint(Color.accentWarm)

            if store.followSystem {
                ThemedDivider().padding(.leading, 0)
                themePicker("Light theme", selection: $store.lightThemeId, dark: false)
                themePicker("Dark theme", selection: $store.darkThemeId, dark: true)
            }
        }
        .padding(Spacing.m)
        .background(cardBackground)
    }

    private func themePicker(_ title: String, selection: Binding<String>, dark: Bool) -> some View {
        HStack {
            Text(title)
                .font(.uiBody)
                .foregroundStyle(Color.textPrimary)
            Spacer()
            Picker(title, selection: selection) {
                ForEach(catalog.all.filter { $0.isDark == dark }) { theme in
                    Text(theme.name).tag(theme.id)
                }
            }
            .pickerStyle(.menu)
            .tint(Color.accentText)
        }
    }

    // MARK: - Text size

    private var textSizeSection: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            header("Text size", trailing: stepNames[store.textStep - 1])
            HStack(spacing: Spacing.s) {
                Text("A")
                    .font(.system(size: 13, design: .serif))
                    .foregroundStyle(Color.textSecondary)
                Slider(
                    value: Binding(
                        get: { Double(store.textStep) },
                        set: { store.textStep = Int($0.rounded()) }
                    ),
                    in: 1...5,
                    step: 1
                )
                .tint(Color.accentWarm)
                .accessibilityLabel("Text size")
                .accessibilityValue(stepNames[store.textStep - 1])
                Text("A")
                    .font(.system(size: 24, design: .serif))
                    .foregroundStyle(Color.textSecondary)
            }
            Text("Adds to the iOS text size in Settings. Spacing grows with it.")
                .font(.captionText)
                .foregroundStyle(Color.textSecondary)
        }
    }

    // MARK: - Theme grid

    private var themeSection: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            header("Theme", trailing: "\(catalog.all.count) built in")
            if store.followSystem {
                Text("Pick the light and dark themes above, or turn off Match system to choose one.")
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)
            }
            LazyVGrid(columns: columns, spacing: Spacing.s) {
                ForEach(catalog.all) { theme in
                    ThemeSwatchCard(theme: theme, isSelected: isSelected(theme)) { select(theme) }
                }
            }
            .opacity(store.followSystem ? 0.45 : 1)
            .disabled(store.followSystem)
        }
    }

    private func isSelected(_ theme: ThemeDefinition) -> Bool {
        store.followSystem ? store.activeTheme.id == theme.id : store.themeId == theme.id
    }

    private func select(_ theme: ThemeDefinition) {
        store.themeId = theme.id
    }

    // MARK: - Density and corners

    private var densitySection: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            header("Density")
            SegmentedChoice(title: "Density", options: AppearanceDensity.allCases.map { ($0, $0.label) }, selection: $store.density)
        }
    }

    private var cornersSection: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            header("Corners")
            SegmentedChoice(title: "Corners", options: AppearanceCorners.allCases.map { ($0, $0.label) }, selection: $store.corners)
        }
    }

    // MARK: - Preview

    private var previewSection: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            header("Preview")
            VStack(alignment: .leading, spacing: Spacing.xs) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Morning pages before the rush")
                        .font(.entryTitle)
                        .foregroundStyle(Color.textPrimary)
                    Spacer()
                    Text("Text")
                        .font(.captionText)
                        .foregroundStyle(Color.tintText)
                        .padding(.horizontal, Spacing.s)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous).fill(Color.tintText.opacity(0.15)))
                }
                Text("Woke up before the alarm for once. Sat by the window with coffee and wrote.")
                    .font(.journalBody)
                    .foregroundStyle(Color.textSecondary)
                    .lineLimit(2)
            }
            .padding(.horizontal, Spacing.cardPaddingH)
            .padding(.vertical, Spacing.cardPaddingV)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(cardBackground)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Preview of a journal entry card")
        }
    }

    // MARK: - Reset

    private var resetButton: some View {
        Button("Reset to Argo defaults") { store.resetToDefaults() }
            .font(.uiBody)
            .foregroundStyle(Color.accentText)
    }

    // MARK: - Helpers

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous)
            .fill(Color.cardBackground)
            .overlay(
                RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous)
                    .stroke(Color.line, lineWidth: 1)
            )
    }

    private func header(_ title: String, trailing: String? = nil) -> some View {
        HStack {
            Text(title.uppercased())
                .font(.captionText.weight(.semibold))
                .foregroundStyle(Color.textSecondary)
            Spacer()
            if let trailing {
                Text(trailing)
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)
            }
        }
        .accessibilityAddTraits(.isHeader)
    }
}

/// One theme in the grid: a mini preview drawn from the theme's own colours, its
/// name, and a checkmark when selected. The card uses the theme's colours, not
/// the active ones, so every swatch looks the way it will once chosen.
private struct ThemeSwatchCard: View {
    let theme: ThemeDefinition
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        let c = theme.colors
        Button(action: action) {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                VStack(alignment: .leading, spacing: 4) {
                    bar(c.textPrimary.color, width: 0.8)
                    bar(c.textSecondary.color, width: 0.55)
                    bar(c.accent.color, width: 0.3)
                }
                .padding(Spacing.s)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous)
                        .fill(c.background.color)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous)
                        .stroke(c.line.color, lineWidth: 1)
                )
                HStack {
                    Text(theme.name)
                        .font(.captionText.weight(.semibold))
                        .foregroundStyle(Color.textPrimary)
                    Spacer()
                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.captionText.weight(.bold))
                            .foregroundStyle(Color.accentText)
                    }
                }
            }
            .padding(Spacing.s)
            .background(
                RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous)
                    .fill(Color.cardBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous)
                    .stroke(isSelected ? Color.accentWarm : Color.line, lineWidth: isSelected ? 2 : 1)
            )
        }
        .argoPlainButton(RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous))
        .accessibilityLabel("\(theme.name) theme, \(theme.isDark ? "dark" : "light")\(isSelected ? ", selected" : "")")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func bar(_ color: Color, width: CGFloat) -> some View {
        GeometryReader { geo in
            RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous).fill(color).frame(width: geo.size.width * width)
        }
        .frame(height: 5)
    }
}

#Preview {
    NavigationStack { AppearanceSettingsView() }
}
