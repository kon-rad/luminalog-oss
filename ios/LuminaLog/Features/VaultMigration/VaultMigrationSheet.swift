import SwiftUI

/// The move of a journal to its vault: the offer, the progress, and how it ended.
struct VaultMigrationSheet: View {

    @ObservedObject var model: VaultMigrationModel
    /// Close without deciding ("Not now"), or after the move ended.
    var required = false
    var close: () -> Void

    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            switch model.state {
            case .hidden, .offer:
                title("Move your journal to your vault")
                card {
                    point("Your entries, conversations, reports and memories move into your own encrypted vault.")
                    point("Nothing is deleted. Your journal stays where it is until the copy has been checked.")
                    point("It takes a few minutes and runs on Argo's server. You can leave the app and come back.")
                }
                Spacer(minLength: 0)
                KeyGatePrimaryButton(title: "Move my journal") { Task { await model.start() } }
                secondary(required ? "Sign out" : "Not now", action: close)
            case .running(let run):
                title("Moving your journal")
                card {
                    Text(run.label).font(.uiBody.weight(.semibold)).foregroundStyle(Color.textPrimary)
                    ProgressView(value: run.fraction).tint(Color.accentWarm)
                    Text("Your journal is paused until the move is finished, so nothing you write is left behind. "
                         + "You can leave the app; the move continues on Argo's server.")
                        .font(.captionText).foregroundStyle(Color.textSecondary)
                }
                Spacer(minLength: 0)
            case .done:
                title("Your journal is in your vault")
                card { point("Everything was copied and checked. You can keep writing as before.") }
                Spacer(minLength: 0)
                KeyGatePrimaryButton(title: "Done", action: close)
            case .failed(let reason):
                title("The move did not finish")
                card {
                    Text(reason).font(.uiBody).foregroundStyle(Color.textPrimary)
                    point("Your original journal is retained. Finish the move before opening your journal.")
                }
                Spacer(minLength: 0)
                KeyGatePrimaryButton(title: "Try again") { Task { await model.start() } }
                secondary(required ? "Sign out" : "Not now", action: close)
            }
        }
        .padding(.horizontal, Spacing.screenMargin)
        .padding(.vertical, Spacing.l)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.appBackground.ignoresSafeArea())
        // While the move runs the sheet stays up: that is what keeps new writes out.
        .interactiveDismissDisabled(model.isRunning)
        // Follow the run while this is on screen, and again on return to the foreground.
        .task(id: "\(model.isRunning) \(scenePhase == .active)") {
            if scenePhase == .active { await model.follow() }
        }
    }

    private func title(_ text: String) -> some View {
        Text(text).font(.journalDetailTitle).foregroundStyle(Color.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func point(_ text: String) -> some View {
        Text(text).font(.uiBody).foregroundStyle(Color.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Spacing.m, content: content)
            .padding(.horizontal, Spacing.cardPaddingH)
            .padding(.vertical, Spacing.cardPaddingV)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous).fill(Color.cardBackground))
            .overlay(RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous).stroke(Color.line, lineWidth: 1))
    }

    private func secondary(_ text: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text).font(.uiBody).foregroundStyle(Color.accentText).frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.plain)
    }
}

/// Keep journal views and their background tasks unmounted until the vault is confirmed.
struct VaultMigrationHost: ViewModifier {
    @ObservedObject var model: VaultMigrationModel
    let uid: String
    let resolver: VaultBackendResolver?
    let signOut: () -> Void
    @State private var ready: String?
    @State private var legacy: String?
    @State private var retry = false
    @State private var attempt = 0

    func body(content: Content) -> some View {
        Group {
            if resolver == nil || ready == uid {
                content
            } else if legacy == uid {
                VaultMigrationSheet(model: model, required: true) {
                    if model.state == .done { attempt += 1 } else { signOut() }
                }
            } else if retry {
                VStack(spacing: Spacing.m) {
                    Text("Your vault could not be opened. Check your connection and try again.")
                    Button("Retry") { attempt += 1 }
                    Button("Sign out", action: signOut)
                }.padding(Spacing.screenMargin)
            } else {
                ProgressView("Opening your journal")
            }
        }
        .task(id: "\(uid)-\(attempt)") {
            guard let resolver else { return }
            retry = false
            legacy = nil
            let answer = await resolver.recheck()
            guard !Task.isCancelled else { return }
            switch answer {
            case .vault: ready = uid
            case .unavailable: retry = true
            case .firestore:
                await model.prepareRequiredMove()
                guard !Task.isCancelled else { return }
                legacy = uid
            }
        }
    }
}

/// Storage settings: the way back to the move for an account that can make it.
struct VaultMigrationStorageSection: View {

    @ObservedObject var model: VaultMigrationModel
    @State private var showing = false

    var body: some View {
        Group {
            if model.state != .hidden {
                ThemedSection(header: "Your vault") {
                    Button { showing = true } label: {
                        ThemedRow {
                            HStack {
                                Text(model.isRunning ? "Moving your journal" : "Move my journal")
                                    .font(.uiBody).foregroundStyle(Color.accentText)
                                Spacer()
                                Image(systemName: "chevron.right").font(.captionText).foregroundStyle(Color.textSecondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .task { await model.refresh() }
        .sheet(isPresented: $showing) { VaultMigrationSheet(model: model) { showing = false } }
    }
}
