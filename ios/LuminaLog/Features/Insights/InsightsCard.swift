import SwiftUI

/// Titled rounded container used for each insight on the dashboard.
struct InsightsCard<Content: View>: View {
    let title: String
    let subtitle: String?
    @ViewBuilder var content: Content

    init(title: String, subtitle: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            VStack(alignment: .leading, spacing: Spacing.xs / 2) {
                Text(title).font(.headline).foregroundStyle(Color.textPrimary)
                if let subtitle {
                    Text(subtitle).font(.captionText).foregroundStyle(Color.textSecondary)
                }
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, Spacing.cardPaddingV)
        .padding(.horizontal, Spacing.cardPaddingH)
        .background(RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous).fill(Color.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous).strokeBorder(Color.line, lineWidth: 1))
    }
}
