import SwiftUI

/// Required AI-data-sharing consent screen (App Store 5.1.1/5.1.2). Shown before
/// any AI call — as a required onboarding step and via `ConsentGate`. Purely
/// presentational; the caller persists consent in `onAgree`.
struct AIConsentView: View {
    let onAgree: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.l) {
                    Text("Your journal & AI")
                        .font(.journalTitle)
                        .foregroundStyle(Color.textPrimary)

                    Text("Argo uses AI to create your summaries, reflections, daily prompts, and voice features. To do that, the **entries, voice recordings, and profile details** you use with an AI feature are sent (over an encrypted connection) to trusted AI providers who process them for you:")
                        .font(.uiBody)
                        .foregroundStyle(Color.textPrimary)

                    VStack(alignment: .leading, spacing: Spacing.s) {
                        providerRow("Morpheus or Venice AI", "summaries, reflections, chat, and prompts, processed either inside a secure hardware enclave (Morpheus) or through Venice AI's anonymized, encrypted-in-transit pipeline")
                        providerRow("Deepgram (with Together AI or Venice AI as backup)", "transcribing your voice & video entries")
                        providerRow("Venice AI", "live voice calls: your voice is transcribed and the reply is spoken on this iPhone, so no audio leaves it; the text of each turn and the journal passages it needs go to Venice AI, which runs the conversational model")
                    }
                    .padding(.horizontal, Spacing.cardPaddingH)
            .padding(.vertical, Spacing.cardPaddingV)
                    .background(RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous).fill(Color.cardBackground))

                    Text("Your journal is encrypted at rest and we can't read your stored entries, but text or audio you use with an AI feature is shared with these providers to generate your results. They process it only to provide these features, never to train their models or for advertising.")
                        .font(.captionText)
                        .foregroundStyle(Color.textSecondary)

                    Text("**Live voice calls work a little differently.** So your companion can recall relevant past entries in real time as you talk, during a call (and only for the length of the call) your device sends its encryption key to our server. The server uses it to decrypt just the entries needed to answer you **in memory only** (never written to disk and never saved) and feeds them to the AI that generates the reply. The key and any decrypted text are wiped the moment the call ends. Unlike our other AI features, which may run inside a secure hardware enclave (Morpheus) or through Venice AI's anonymized pipeline, **live voice currently runs on a conventional AI provider (Venice AI)**: no enclave model is yet fast enough for real-time speech. Bringing voice into the enclave is on our roadmap. This applies only to live voice calls; your stored journal, text features, transcription, and search stay encrypted and unreadable to us, as always.")
                        .font(.captionText)
                        .foregroundStyle(Color.textSecondary)

                    Link("Privacy Policy", destination: URL(string: "https://myargoquest.com/privacy")!)
                        .font(.uiBody.weight(.semibold))
                        .foregroundStyle(Color.accentWarm)
                }
                .padding(Spacing.l)
            }
            VStack(spacing: Spacing.s) {
                Text("By continuing, you agree to this processing.")
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)
                Button(action: onAgree) {
                    Text("I Agree & Continue")
                        .font(.uiBody.weight(.semibold))
                        .foregroundStyle(Color.onAccent)
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .background(RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous).fill(Color.accentWarm))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("I Agree and Continue")
            }
            .padding(Spacing.l)
        }
        .background(Color.appBackground.ignoresSafeArea())
    }

    private func providerRow(_ name: String, _ purpose: String) -> some View {
        HStack(alignment: .top, spacing: Spacing.s) {
            Image(systemName: "circle.fill").font(.system(size: 6)).foregroundStyle(Color.accentWarm).padding(.top, 7)
            (Text(name).font(.uiBody.weight(.semibold)) + Text(", \(purpose)").font(.uiBody))
                .foregroundStyle(Color.textPrimary)
        }
    }
}

#Preview { AIConsentView(onAgree: {}) }
