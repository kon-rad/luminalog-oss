import SwiftUI

/// A small auto-dismissing confirmation pill anchored to the bottom of the view.
private struct ToastModifier: ViewModifier {
    @Binding var message: String?
    let duration: Duration
    let symbol: String?
    let bottomInset: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if let message {
                HStack(spacing: Spacing.s) {
                    if let symbol {
                        Image(systemName: symbol)
                            .foregroundStyle(Color.accentText)
                            .accessibilityHidden(true)
                    }
                    Text(message)
                }
                    .font(.captionText.weight(.semibold))
                    .foregroundStyle(Color.textPrimary)
                    .padding(.horizontal, Spacing.m)
                    .padding(.vertical, Spacing.s)
                    .background(RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous).fill(Color.cardBackground))
                    .overlay(RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous).strokeBorder(Color.line, lineWidth: 1))
                    .padding(.bottom, bottomInset)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                    .task(id: message) {
                        try? await Task.sleep(for: duration)
                        guard !Task.isCancelled else { return }
                        self.message = nil
                    }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: message)
    }
}

extension View {
    /// Shows a transient toast whenever `message` becomes non-nil, then clears it.
    /// `duration` defaults to a short confirmation-length pill (e.g. "Copied!");
    /// pass a longer value for a toast carrying a full sentence, like an error.
    func toast(message: Binding<String?>, duration: Duration = .seconds(1.8),
               symbol: String? = nil, bottomInset: CGFloat = Spacing.xl) -> some View {
        modifier(ToastModifier(message: message, duration: duration, symbol: symbol, bottomInset: bottomInset))
    }
}
