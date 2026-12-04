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

                    Text("Argo uses AI to create your summaries, reflections, daily prompts, and voice features. When you use hosted AI, Argo sends the **entries, voice recordings, and profile details** needed for that feature to its provider over an encrypted connection.")
                        .font(.uiBody)
                        .foregroundStyle(Color.textPrimary)

                    VStack(alignment: .leading, spacing: Spacing.s) {
                        providerRow("Morpheus or Venice AI", "summaries, reflections, chat, and prompts, processed either inside a secure hardware enclave (Morpheus) or through Venice AI's anonymized, encrypted-in-transit pipeline")
                        providerRow("Deepgram (with Together AI or Venice AI as backup)", "transcribing your voice & video entries")
                        providerRow("Your selected conversation provider", "generates hosted text and voice replies using your conversation and relevant journal context")
                    }
                    .padding(.horizontal, Spacing.cardPaddingH)
            .padding(.vertical, Spacing.cardPaddingV)
                    .background(RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous).fill(Color.cardBackground))

                    Text("Your journal is encrypted at rest and we can't read your stored entries, but text or audio you use with an AI feature is shared with these providers to generate your results. When you choose your own hosted provider, its privacy and retention terms apply.")
                        .font(.captionText)
                        .foregroundStyle(Color.textSecondary)

                    Text("**Voice conversations on this iPhone.** Speech recognition and speech playback run on this device. When you choose a local model, it also generates your replies here. For hosted replies, your phone decrypts relevant journal context and sends that text and your conversation through Argo’s proxy to the provider configured in AI settings. Your journal encryption key stays on your device.")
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
