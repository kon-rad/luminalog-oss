import SwiftUI

/// Themed replacement for `Picker(.segmented)`: a row of equal segments on a `secondaryBackground`
/// track, the selected segment drawn as a `cardBackground` tile with a 1 px `line` border.
/// Radii follow `CornerRadius`, so it honours the user's corner setting.
/// (Named `ThemedPillSegmented` to avoid clashing with a sibling `ThemedSegmented`.)
struct ThemedPillSegmented<Value: Hashable>: View {
    let options: [Value]
    @Binding var selection: Value
    let title: (Value) -> String
    var accessibilityLabel: String = "Section"

    var minimumSegmentHeight: CGFloat = 36

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { option in
                let selected = option == selection
                Button {
                    selection = option
                } label: {
                    Text(title(option))
                        .font(.captionText.weight(selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.textPrimary : Color.textSecondary)
                        .frame(maxWidth: .infinity, minHeight: minimumSegmentHeight)
                        .background(
                            RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous)
                                .fill(selected ? Color.cardBackground : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous)
                                .strokeBorder(selected ? Color.line : Color.clear, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                }
                .argoPlainButton(RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous)
                .fill(Color.secondaryBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous)
                .strokeBorder(Color.line, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabel)
    }
}
