import SwiftUI

/// Prompt card — the hero daily-prompt treatment on Home (design §2)
/// and the compact list-item treatment on the Prompts tab (design §4).
struct PromptCard: View {

    enum Variant {
        /// Large card with a prominent CTA button.
        case hero(actionTitle: String)
        /// Compact row with a trailing "→" button.
        case listItem
    }

    let question: String
    let variant: Variant
    let action: () -> Void

    /// Hero daily-prompt card with a CTA button.
    static func hero(
        question: String,
        actionTitle: String,
        action: @escaping () -> Void
    ) -> PromptCard {
        PromptCard(question: question, variant: .hero(actionTitle: actionTitle), action: action)
    }

    /// Compact prompt row with a trailing "→" button (Prompts tab).
    static func listItem(
        question: String,
        action: @escaping () -> Void
    ) -> PromptCard {
        PromptCard(question: question, variant: .listItem, action: action)
    }

    var body: some View {
        switch variant {
        case .hero(let actionTitle):
            heroBody(actionTitle: actionTitle)
        case .listItem:
            listItemBody
        }
    }

    // MARK: Hero

    private func heroBody(actionTitle: String) -> some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            Text("\u{201C}\(question)\u{201D}")
                .font(.promptQuote)
                .foregroundStyle(Color.textPrimary)
                .fixedSize(horizontal: false, vertical: true)

            Button(action: action) {
                Text(actionTitle)
                    .font(.uiBody.weight(.semibold))
                    .foregroundStyle(Color.onAccent)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(
                        RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous)
                            .fill(Color.accentWarm)
                    )
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, Spacing.cardPaddingV)
        .padding(.horizontal, Spacing.cardPaddingH)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: CornerRadius.xLarge, style: .continuous)
                .fill(Color.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: CornerRadius.xLarge, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color.accentWarm.opacity(0.20),
                                    Color.accentWarm.opacity(0.04),
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                )
        )
    }

    // MARK: List item

    private var listItemBody: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            Text("\u{201C}\(question)\u{201D}")
                .font(.promptQuoteCompact)
                .foregroundStyle(Color.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("Prompt: \(question)")

            HStack(spacing: Spacing.m) {
                Button(action: action) {
                    HStack(spacing: Spacing.xs) {
                        Image(systemName: "square.and.pencil")
                        Text("Journal about this")
                    }
                    .font(.captionText.weight(.semibold))
                    .foregroundStyle(Color.accentWarm)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Journal about this prompt: \(question)")

                Spacer()

                CopyButton(text: question, accessibilityText: "Copy prompt")
            }
        }
        .padding(.vertical, Spacing.cardPaddingV)
        .padding(.horizontal, Spacing.cardPaddingH)
        .background(
            RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous)
                .fill(Color.cardBackground)
        )
    }
}

// MARK: - Previews

#Preview("Light") {
    PromptCardPreview()
}

#Preview("Dark") {
    PromptCardPreview()
        .preferredColorScheme(.dark)
}

private struct PromptCardPreview: View {
    var body: some View {
        ZStack {
            Color.appBackground.ignoresSafeArea()
            ScrollView {
                VStack(spacing: Spacing.m) {
                    PromptCard.hero(
                        question: MockData.profile.dailyPrompt?.text ?? MockData.cannedDailyPrompt,
                        actionTitle: "Start Journaling",
                        action: {}
                    )
                    ForEach(MockData.cannedPrompts.prefix(3), id: \.self) { prompt in
                        PromptCard.listItem(question: prompt, action: {})
                    }
                }
                .padding()
            }
        }
    }
}
