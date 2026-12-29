import SwiftUI

/// Themed button style for the Home screens: a `CornerRadius.medium` rounded rectangle,
/// never the system bordered styles (their radius ignores the Corners setting).
struct HomeActionButtonStyle: ButtonStyle {
    enum Kind { case filled, outline, danger }
    var kind: Kind = .filled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous)
        configuration.label
            .font(.uiBody.weight(.semibold))
            .foregroundStyle(foreground)
            .frame(minHeight: 44)
            .padding(.horizontal, Spacing.m)
            .background(fill, in: shape)
            .overlay(shape.strokeBorder(stroke, lineWidth: 1))
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(shape)
            .argoButtonHighlight(shape)
    }

    private var foreground: Color {
        switch kind {
        case .filled: return Color.onAccent
        case .outline: return Color.accentText
        case .danger: return Color.danger
        }
    }

    private var fill: Color { kind == .filled ? Color.accentWarm : Color.clear }

    private var stroke: Color {
        switch kind {
        case .filled: return Color.clear
        case .outline: return Color.line
        case .danger: return Color.danger
        }
    }
}
