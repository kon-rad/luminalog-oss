import SwiftUI

/// Themed replacement for `Picker(.segmented)`. The system control ignores the corner and
/// theme settings; this one draws RoundedRectangle(CornerRadius) tokens and a 1 px line border.
/// (Named `SegmentedChoice` to stay distinct from other segmented controls.)
struct SegmentedChoice<Value: Hashable>: View {
    let title: String
    let options: [(value: Value, label: String)]
    @Binding var selection: Value

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options.indices, id: \.self) { i in
                let option = options[i]
                let selected = option.value == selection
                Button {
                    selection = option.value
                } label: {
                    Text(option.label)
                        .font(.uiBody.weight(selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.onAccent : Color.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .background(
                            RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous)
                                .fill(selected ? Color.accentWarm : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .argoPlainButton(RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .frame(minHeight: 44)
        .background(
            RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous)
                .fill(Color.secondaryBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous)
                .strokeBorder(Color.line, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }
}
