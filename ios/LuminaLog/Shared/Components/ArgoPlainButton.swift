import SwiftUI

extension View {
    func argoPlainButton() -> some View {
        argoPlainButton(RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous))
    }

    func argoPlainButton<S: Shape>(_ shape: S) -> some View {
        #if os(visionOS)
        buttonStyle(SpatialButtonStyle(shape: shape))
        #else
        buttonStyle(.plain)
        #endif
    }

    // Apply after sizing and decoration so gaze and pinch use the same surface,
    // including the transparent space between icons, titles and accessories.
    func argoButtonHighlight<S: Shape>(_ shape: S) -> some View {
        #if os(visionOS)
        self.contentShape(.interaction, shape)
            .contentShape(.hoverEffect, shape)
            .hoverEffect(.highlight)
        #else
        self
        #endif
    }
}

#if os(visionOS)
private struct SpatialButtonStyle<S: Shape>: ButtonStyle {
    let shape: S
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.7 : 1)
            .argoButtonHighlight(shape)
            .hoverEffectDisabled(!enabled)
    }
}
#endif
