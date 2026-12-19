import SwiftUI

/// Labeled transcript/OCR section with serif body text.
/// Transcript text is fully visible so the complete recording can be read in context.
struct TranscriptBlock: View {

    /// Section label, e.g. "Transcribed text" or "Transcript".
    let label: String
    let text: String
    /// When set, an "Edit" button is shown in the header's top-right corner.
    var onEdit: (() -> Void)? = nil
    /// Text the header's copy button copies. Defaults to `text`; pass an empty
    /// string when `text` is a placeholder (e.g. "No transcript yet.") so the
    /// copy button disables instead of copying the placeholder.
    var copyText: String? = nil
    /// Handwriting transcriptions contain headings and lists from the page.
    var rendersMarkdown = false

    private var resolvedCopyText: String {
        copyText ?? text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(alignment: .firstTextBaseline) {
                Text(label.uppercased())
                    .font(.captionText.weight(.semibold))
                    .foregroundStyle(Color.textSecondary)
                    .kerning(0.8)
                Spacer()
                CopyButton(text: resolvedCopyText, accessibilityText: "Copy \(label.lowercased())")
                if let onEdit {
                    Button(action: onEdit) {
                        HStack(spacing: Spacing.xs) {
                            Image(systemName: "pencil")
                            Text("Edit")
                        }
                        .font(.captionText.weight(.semibold))
                        .foregroundStyle(Color.accentWarm)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Edit transcript")
                }
            }

            if rendersMarkdown && !resolvedCopyText.isEmpty {
                MarkdownText(text, style: .handwritten)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(text)
                    .font(.journalBody)
                    .foregroundStyle(Color.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Spacing.m)
        .background(
            RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous)
                .fill(Color.secondaryBackground)
        )
    }
}

// MARK: - Previews

#Preview("Light") {
    TranscriptBlockPreview()
}

#Preview("Dark") {
    TranscriptBlockPreview()
        .preferredColorScheme(.dark)
}

private struct TranscriptBlockPreview: View {
    var body: some View {
        ZStack {
            Color.appBackground.ignoresSafeArea()
            ScrollView {
                VStack(spacing: Spacing.m) {
                    TranscriptBlock(
                        label: "Transcript",
                        text: MockData.journalEntries.first(where: { $0.type == .voice })?.content
                            ?? MockData.journalEntries[0].content
                    )
                    TranscriptBlock(
                        label: "Transcribed text",
                        text: "A short note that fits well within eight lines."
                    )
                }
                .padding()
            }
        }
    }
}
