import SwiftUI

/// One-time notice before the first persona chat. Package D presents it when
/// `PersonaNoticeStore().hasSeenSharingNotice` is false, then calls `onContinue`.
struct PersonaSharingNoticeSheet: View {
    let context: PersonaContext
    let onContinue: () -> Void
    let onCancel: () -> Void

    private var shared: [String] {
        var items: [String] = []
        if context.sharing.memories { items.append("Your memories") }
        if context.sharing.journalEntries { items.append("Your journal entries") }
        if context.sharing.biography { items.append("Your biography") }
        if context.sharing.pastConversations { items.append("Memories from your past conversations with this persona") }
        return items
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            Text("What \(context.persona.name) can see")
                .font(.journalDetailTitle)
                .foregroundStyle(Color.textPrimary)
            Text("To make the conversation personal, the app sends this to the AI model that plays \(context.persona.name):")
                .font(.uiBody)
                .foregroundStyle(Color.textSecondary)
            if shared.isEmpty {
                Label("Nothing. You turned every option off.", systemImage: "lock.fill")
                    .font(.uiBody)
                    .foregroundStyle(Color.textPrimary)
            } else {
                ForEach(shared, id: \.self) { item in
                    Label(item, systemImage: "checkmark.circle.fill")
                        .font(.uiBody)
                        .foregroundStyle(Color.textPrimary)
                }
            }
            Text("You can change this on the persona's page before any conversation.")
                .font(.captionText)
                .foregroundStyle(Color.textTertiary)
            Spacer(minLength: 0)
            Button(action: onContinue) {
                Text("Continue")
                    .font(.uiBody.weight(.semibold))
                    .foregroundStyle(Color.onAccent)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous).fill(Color.accentWarm))
            }
            Button("Not now", action: onCancel)
                .font(.uiBody)
                .foregroundStyle(Color.textSecondary)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .padding(Spacing.screenMargin)
        .background(Color.appBackground.ignoresSafeArea())
    }
}

#Preview("Sharing notice") {
    PersonaSharingNoticeSheet(
        context: PersonaContext(persona: PersonaFixtures.curie, sharing: PersonaSharing()),
        onContinue: {}, onCancel: {}
    )
}
