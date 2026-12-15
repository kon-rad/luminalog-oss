import SwiftUI

/// The move of a journal to its vault: the offer, the progress, and how it ended.
struct VaultMigrationSheet: View {

    @ObservedObject var model: VaultMigrationModel
    /// Close without deciding ("Not now"), or after the move ended.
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
                    point("Argo's server uses your journal key during the move and does not keep it.")
                }
                Spacer(minLength: 0)
                KeyGatePrimaryButton(title: "Move my journal") { Task { await model.start() } }
                secondary("Not now", action: close)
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
                    point("Your journal is unchanged and works as before.")
                }
                Spacer(minLength: 0)
                KeyGatePrimaryButton(title: "Try again") { Task { await model.start() } }
                secondary("Not now", action: close)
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

/// Offers the move after launch and rebuilds the journal screens once the account is on its vault.
struct VaultMigrationHost: ViewModifier {

    @ObservedObject var model: VaultMigrationModel
    let uid: String

    func body(content: Content) -> some View {
        content
            .id(model.switches)
            .task(id: uid) { await model.refresh() }
            .sheet(isPresented: $model.presented) {
                VaultMigrationSheet(model: model) {
                    if model.state == .done { model.presented = false } else { model.snooze() }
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
