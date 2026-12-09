import SwiftUI

/// Full-screen cover that starts a conversation with a persona: the one-time sharing
/// notice first, then a new persona text chat or a persona voice call. Both are stored
/// in the persona collection, never in `chats`. `RootView` presents it for a
/// `PersonaConversationRequest` raised by the Personas screen.
@MainActor
struct PersonaConversationCover: View {

    let request: PersonaConversationRequest

    @EnvironmentObject private var services: AppServices
    @Environment(\.dismiss) private var dismiss
    @State private var noticeAccepted = PersonaNoticeStore().hasSeenSharingNotice
    @State private var chat: Chat?
    @State private var failure: String?

    var body: some View {
        if !noticeAccepted {
            PersonaSharingNoticeSheet(
                context: request.context,
                onContinue: {
                    PersonaNoticeStore().hasSeenSharingNotice = true
                    noticeAccepted = true
                },
                onCancel: { dismiss() }
            )
            .background(Color.appBackground.ignoresSafeArea())
        } else if request.kind == .voice {
            VoiceCallView(
                voice: services.voice,
                chats: services.chats,
                credits: services.credits,
                persona: request.context,
                onViewTranscript: { _ in dismiss() },
                onInsufficientCredits: { dismiss() }
            )
            .tracksInterruptionSurface(services.activity)
        } else {
            textChat
                .tracksInterruptionSurface(services.activity)
        }
    }

    @ViewBuilder
    private var textChat: some View {
        if let chat {
            NavigationStack {
                ChatView(
                    chatId: chat.id,
                    kind: .text,
                    title: chat.title,
                    isNew: true,
                    chats: services.chats,
                    ai: services.ai,
                    speech: services.speech,
                    persona: request.context
                )
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Done") { dismiss() }
                            .foregroundStyle(Color.accentWarm)
                    }
                }
            }
        } else if let failure {
            VStack(spacing: Spacing.m) {
                Text(failure)
                    .font(.uiBody)
                    .foregroundStyle(Color.textPrimary)
                Button("Retry") { self.failure = nil }
                Button("Dismiss") { dismiss() }
                    .foregroundStyle(Color.accentWarm)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.appBackground.ignoresSafeArea())
        } else {
            ProgressView()
                .tint(Color.accentWarm)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.appBackground.ignoresSafeArea())
                .task {
                    do {
                        let created = try await services.chats.createPersonaChat(
                            kind: .text, title: request.context.persona.name, persona: ChatPersona(request.context)
                        )
                        chat = created
                        await services.personaService.recordConversation(personaID: request.context.persona.id,
                            chatID: created.id, owner: created.userId, rating: nil)
                    } catch {
                        failure = error.localizedDescription
                    }
                }
        }
    }
}
