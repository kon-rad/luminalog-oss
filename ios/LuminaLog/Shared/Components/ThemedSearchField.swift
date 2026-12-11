import SwiftUI

/// Search input that follows the user's theme: card fill, line border, corner style and body font.
struct ThemedSearchField: View {
    let placeholder: String
    @Binding var text: String

    var body: some View {
        HStack(spacing: Spacing.s) {
            Image(systemName: "magnifyingglass").foregroundStyle(Color.textTertiary)
            TextField(placeholder, text: $text)
                .font(.uiBody)
                .foregroundStyle(Color.textPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Color.textTertiary)
                }
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, Spacing.m)
        .frame(minHeight: 44)
        .background(RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous).fill(Color.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous).stroke(Color.line, lineWidth: 1))
    }
}
