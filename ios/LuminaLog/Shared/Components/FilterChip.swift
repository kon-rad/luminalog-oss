import SwiftUI

/// Shared journal and persona filter, using the user's configured corner style.
struct FilterChip: View {
    let title: String
    var systemImage: String? = nil
    var tint: Color = .accentWarm
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let systemImage { Image(systemName: systemImage) }
                Text(title)
            }
            .font(.captionText.weight(.semibold))
            .foregroundStyle(isSelected ? Color.onAccent : tint)
            .padding(.horizontal, Spacing.m)
            .frame(minHeight: 32)
            .background(RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous).fill(isSelected ? tint : tint.opacity(0.15)))
            .contentShape(RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Filter: \(title)")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}
