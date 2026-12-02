import SwiftUI

/// Themed replacement for a grouped `Form` / `List` section.
///
/// The system grouped styles draw their own corner radius and colours, so they ignore the
/// user's corner and theme settings. These views draw the same structure with theme tokens:
/// a card (`cardBackground`, `CornerRadius.large`, 1 px `line` border) holding rows separated
/// by hairlines. Use inside a `ThemedScroll`.
struct ThemedSection<Content: View>: View {
    var header: String? = nil
    var footer: String? = nil
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            if let header {
                Text(header)
                    .font(.captionText.weight(.semibold))
                    .textCase(.uppercase)
                    .foregroundStyle(Color.textSecondary)
                    .padding(.horizontal, Spacing.xs)
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(spacing: 0) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.cardBackground)
                .clipShape(RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous)
                        .strokeBorder(Color.line, lineWidth: 1)
                )
            if let footer {
                Text(footer)
                    .font(.captionText)
                    .foregroundStyle(Color.textTertiary)
                    .padding(.horizontal, Spacing.xs)
            }
        }
    }
}

/// One row inside a `ThemedSection`: horizontal and vertical padding from the density tokens,
/// at least 44 pt tall.
struct ThemedRow<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(.horizontal, Spacing.cardPaddingH)
            .padding(.vertical, Spacing.cardPaddingV)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
    }
}

/// Hairline between rows of a `ThemedSection`.
struct ThemedDivider: View {
    var body: some View {
        Rectangle()
            .fill(Color.line)
            .frame(height: 1)
            .padding(.leading, Spacing.cardPaddingH)
    }
}

/// Scrolling page container for themed sections: app background, screen margins, card gaps.
struct ThemedScroll<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.m) { content }
                .padding(.horizontal, Spacing.screenMargin)
                .padding(.vertical, Spacing.s)
        }
        .background(Color.appBackground.ignoresSafeArea())
    }
}

#Preview {
    ThemedScroll {
        ThemedSection(header: "Details", footer: "Footer text") {
            ThemedRow { Text("First row") }
            ThemedDivider()
            ThemedRow { Text("Second row") }
        }
    }
}
