import SwiftUI

// MARK: - Message bubble

/// One chat bubble (design §7): user messages sit right in the warm accent,
/// assistant messages sit left on a card surface. Soft, asymmetric corners
/// give the conversation the app's hand-made feel.
struct MessageBubble: View {

    let text: String
    let role: MessageRole
    /// Streaming replies show a subtle trailing cursor.
    var isStreaming: Bool = false
    /// Failed sends render dimmed with a warning tint.
    var isFailed: Bool = false
    /// Tighter spacing for the voice call Messages tab.
    var compact: Bool = false

    private var isUser: Bool { role == .user }

    /// Assistant replies render the LLM's Markdown; user messages and the live
    /// streaming bubble stay plain text (users type prose, and half-streamed
    /// Markdown would flicker until the reply completes).
    private var rendersMarkdown: Bool { !isUser && !isStreaming }

    var body: some View {
        HStack {
            if isUser { Spacer(minLength: 48) }

            HStack(alignment: .bottom, spacing: Spacing.xs) {
                bubbleContent
                    .textSelection(.enabled)
                CopyButton(
                    text: text,
                    accessibilityText: "Copy \(isUser ? "your" : "Argo's") message",
                    iconOnly: true,
                    compact: compact,
                    tint: .accentText
                )
            }
                .padding(.horizontal, Spacing.s + Spacing.xs)
                .padding(.vertical, Spacing.s)
                .background(bubbleShape.fill(fillColor))
                .overlay(bubbleShape.strokeBorder(Color.line, lineWidth: 1))
                .overlay {
                    if isFailed {
                        bubbleShape.stroke(Color.tintVoice.opacity(0.6), lineWidth: 1)
                    }
                }
                .opacity(isFailed ? 0.7 : 1)

            if !isUser { Spacer(minLength: 48) }
        }
    }

    @ViewBuilder
    private var bubbleContent: some View {
        if rendersMarkdown {
            MarkdownText(text, style: .chatBubble)
        } else {
            Text(text + (isStreaming ? " …" : ""))
                .font(.uiBody)
                .foregroundStyle(Color.textPrimary)
        }
    }

    private var fillColor: Color {
        isUser ? Color.accentTint : Color.cardBackground
    }

    private var bubbleShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: CornerRadius.medium,
            bottomLeadingRadius: isUser ? CornerRadius.medium : CornerRadius.small,
            bottomTrailingRadius: isUser ? CornerRadius.small : CornerRadius.medium,
            topTrailingRadius: CornerRadius.medium,
            style: .continuous
        )
    }
}

// MARK: - Timestamp caption

/// Small relative timestamp shown under the last bubble of a same-role run.
struct BubbleTimestamp: View {

    let date: Date
    let role: MessageRole

    var body: some View {
        Text(date.formatted(.relative(presentation: .named)))
            .font(.captionText)
            .foregroundStyle(Color.textSecondary)
            .frame(maxWidth: .infinity, alignment: role == .user ? .trailing : .leading)
            .padding(role == .user ? .trailing : .leading, Spacing.xs)
    }
}

// MARK: - Typing indicator

/// Three softly pulsing dots while waiting for the first streamed token.
///
/// The pulse is computed from the clock by a `TimelineView`, not by a repeating implicit animation.
/// A `repeatForever` animation started in `onAppear` also animated the dots' layout position while
/// the first message was being sent (list, banner and keyboard all changing at once), so on the
/// first reply the dots flew out of their bubble. A clock-driven pulse has no animation to inherit.
struct TypingIndicator: View {

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let period = 1.1
    private static let stagger = 0.6

    /// 0...1 pulse for one dot at a point in time.
    static func phase(at time: TimeInterval, index: Int) -> Double {
        (sin(time * 2 * .pi / period - Double(index) * stagger) + 1) / 2
    }

    var body: some View {
        HStack {
            TimelineView(.animation(paused: reduceMotion)) { context in
                let time = context.date.timeIntervalSinceReferenceDate
                HStack(spacing: Spacing.xs + 1) {
                    ForEach(0..<3, id: \.self) { index in
                        let phase = reduceMotion ? 1 : Self.phase(at: time, index: index)
                        Circle()
                            .fill(Color.textSecondary)
                            .frame(width: 7, height: 7)
                            .scaleEffect(0.55 + 0.45 * phase)
                            .opacity(0.4 + 0.6 * phase)
                    }
                }
                .transaction { $0.animation = nil }
            }
            .padding(.horizontal, Spacing.m)
            .padding(.vertical, Spacing.m - Spacing.xs)
            .background(
                UnevenRoundedRectangle(
                    topLeadingRadius: CornerRadius.large,
                    bottomLeadingRadius: CornerRadius.small,
                    bottomTrailingRadius: CornerRadius.large,
                    topTrailingRadius: CornerRadius.large,
                    style: .continuous
                )
                .fill(Color.cardBackground)
            )

            Spacer(minLength: 48)
        }
        .accessibilityLabel("The companion is thinking")
    }
}

// MARK: - Previews

#Preview("Bubbles") {
    ZStack {
        Color.appBackground.ignoresSafeArea()
        VStack(spacing: Spacing.s) {
            MessageBubble(text: "How was my week, honestly?", role: .user)
            BubbleTimestamp(date: .now.addingTimeInterval(-3600), role: .user)
            MessageBubble(
                text: "You protected your mornings better than usual, and it shows in what you wrote.",
                role: .assistant
            )
            MessageBubble(text: "Reading back through your entries", role: .assistant, isStreaming: true)
            MessageBubble(text: "This one didn't send.", role: .user, isFailed: true)
            TypingIndicator()
        }
        .padding()
    }
}

#Preview("Bubbles Dark") {
    ZStack {
        Color.appBackground.ignoresSafeArea()
        VStack(spacing: Spacing.s) {
            MessageBubble(text: "How was my week, honestly?", role: .user)
            MessageBubble(
                text: "You protected your mornings better than usual, and it shows in what you wrote.",
                role: .assistant
            )
            TypingIndicator()
        }
        .padding()
    }
    .preferredColorScheme(.dark)
}
