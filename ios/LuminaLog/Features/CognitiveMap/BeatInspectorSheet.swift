import SwiftUI

/// Locates a beat's quote inside the entry text.
///
/// "Always traceable" is the promise the map makes: every beat points back at the
/// exact words the writer wrote, checkable in one tap. The server verifies each quote
/// is a verbatim substring before the map is ever stored, so the offset is normally
/// exact. The search fallback covers the one case that survives that check, an entry
/// edited after mapping, where the offset has drifted but the sentence still exists.
/// If the sentence is gone entirely we highlight nothing rather than guess.
enum BeatQuoteHighlighter {

    static func range(in content: String, for beat: Beat) -> Range<String.Index>? {
        guard !beat.quote.isEmpty else { return nil }

        // Preferred path: the recorded UTF-16 offset, validated against the text.
        if beat.quoteStart >= 0,
           let start = String.Index(utf16Offset: beat.quoteStart, in: content) as String.Index?,
           start < content.endIndex,
           let end = content.index(start, offsetBy: beat.quote.count, limitedBy: content.endIndex),
           content[start..<end] == beat.quote {
            return start..<end
        }

        // Fallback: find it. Never highlight a range we have not verified.
        return content.range(of: beat.quote)
    }

    /// The entry text with the beat's quote emphasised in place.
    static func highlight(content: String, beat: Beat) -> AttributedString {
        var attributed = AttributedString(content)
        guard
            let stringRange = range(in: content, for: beat),
            let attributedRange = Range(stringRange, in: attributed)
        else { return attributed }

        attributed[attributedRange].backgroundColor =
            CognitiveMapTheme.color(for: beat.domain).opacity(0.22)
        attributed[attributedRange].inlinePresentationIntent = .stronglyEmphasized
        return attributed
    }
}

/// What a tapped beat opens: the beat, the sentence it came from in context, and any
/// connected Memory Facts so the user can jump straight to every other place it appeared.
struct BeatInspectorSheet: View {

    let beat: Beat
    let entryId: String
    let entryContent: String
    let connectedFacts: [UserFact]
    var factsViewModel: UserFactsViewModel? = nil

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var services: AppServices

    init(
        beat: Beat,
        entryId: String = "",
        entryContent: String,
        connectedFacts: [UserFact] = [],
        factsViewModel: UserFactsViewModel? = nil
    ) {
        self.beat = beat
        self.entryId = entryId
        self.entryContent = entryContent
        self.connectedFacts = connectedFacts
        self.factsViewModel = factsViewModel
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.l) {
                    header
                    Divider().overlay(Color.line)
                    Text(BeatQuoteHighlighter.highlight(content: entryContent, beat: beat))
                        .font(.journalBody)
                        .foregroundStyle(Color.textPrimary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !connectedFacts.isEmpty {
                        Divider().overlay(Color.line)
                        connectedMemoriesSection
                    }
                }
                .padding(Spacing.screenMargin)
            }
            .background(Color.appBackground)
            #if os(iOS)
            .toolbarBackground(Color.appBackground, for: .navigationBar)
            #endif
            .navigationTitle("In your words")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(Color.accentText)
                }
            }
            .navigationDestination(for: UserFactsRoute.self) { route in
                if let vm = factsViewModel {
                    UserFactsDestinationView(route: route, viewModel: vm, services: services, onPrompt: { _ in })
                }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text(beat.text)
                .font(.journalDetailTitle)
                .foregroundStyle(Color.textPrimary)

            HStack(spacing: Spacing.s) {
                Circle()
                    .fill(CognitiveMapTheme.color(for: beat.domain))
                    .frame(width: 8, height: 8)
                Text("\(beat.kind.rawValue.capitalized) \u{00B7} \(beat.domain.rawValue.capitalized)")
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)
                if beat.isKeeper {
                    Text("Keeper")
                        .font(.captionText)
                        .foregroundStyle(Color.goldSurface)
                }
            }

            if !beat.mentions.isEmpty {
                Text(beat.mentions.map(\.surface).joined(separator: " \u{00B7} "))
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var connectedMemoriesSection: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text("Connected memories")
                .font(.sectionHeader)
                .foregroundStyle(Color.textSecondary)
            ForEach(connectedFacts) { fact in
                if factsViewModel != nil {
                    NavigationLink(value: UserFactsRoute.fact(fact.id)) {
                        connectedMemoryCard(fact)
                    }
                    .buttonStyle(.plain)
                } else {
                    connectedMemoryCard(fact)
                }
            }
        }
    }

    private func connectedMemoryCard(_ fact: UserFact) -> some View {
        let count = fact.evidence.count
        let placeText = count == 1 ? "Mentioned in 1 place" : "Mentioned in \(count) places"
        return HStack(alignment: .top, spacing: Spacing.s) {
            Image(systemName: fact.category.systemImage)
                .font(.system(size: 16))
                .foregroundStyle(Color.accentWarm)
                .frame(width: 22, alignment: .center)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(fact.statement)
                    .font(.uiBody)
                    .foregroundStyle(Color.textPrimary)
                    .multilineTextAlignment(.leading)
                HStack(spacing: Spacing.s) {
                    Text("\(fact.importance)/10")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentWarm)
                    if count > 0 {
                        Text(placeText)
                            .font(.captionText)
                            .foregroundStyle(Color.textSecondary)
                    }
                }
            }
            Spacer(minLength: 4)
            if factsViewModel != nil {
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(Color.textSecondary)
                    .padding(.top, 4)
            }
        }
        .padding(.horizontal, Spacing.cardPaddingH)
        .padding(.vertical, Spacing.cardPaddingV)
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: CornerRadius.large))
        .overlay(
            RoundedRectangle(cornerRadius: CornerRadius.large)
                .strokeBorder(Color.line, lineWidth: 1)
        )
    }
}
