import SwiftUI

/// `#if DEBUG`-only panel for the Hermes Bridge feature
/// (`docs/features/hermes-bridge.md`): pairs with the `hermes-bridge`
/// gateway, then shows recent tasks/changes and a live `run_hermes.sh`
/// session. Presented as a sheet from `SettingsView`'s developer-tools
/// section.
struct HermesBridgeView: View {

    private enum Tab: String, CaseIterable { case tasks = "Tasks", changes = "Changes", live = "Live" }

    @Environment(\.dismiss) private var dismiss
    @StateObject private var viewModel: HermesBridgeViewModel
    @State private var tab: Tab = .tasks
    @State private var inputText = ""

    init(viewModel: @autoclosure @escaping () -> HermesBridgeViewModel) {
        _viewModel = StateObject(wrappedValue: viewModel())
    }

    var body: some View {
        NavigationStack {
            Group {
                switch viewModel.pairingState {
                case .unpaired:
                    PairingFormView(viewModel: viewModel)
                case .paired:
                    pairedBody
                }
            }
            .navigationTitle("Hermes Bridge")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Close") { dismiss() }.foregroundStyle(Color.accentText)
                }
                if case .paired = viewModel.pairingState {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("Unpair", role: .destructive) { viewModel.unpair() }.foregroundStyle(Color.danger)
                    }
                }
            }
            #if os(iOS)
            .toolbarBackground(Color.appBackground, for: .navigationBar)
            #endif
        }
        .presentationBackground(Color.appBackground)
        .presentationCornerRadius(CornerRadius.xLarge)
    }

    private var pairedBody: some View {
        VStack(spacing: 0) {
            HermesSegmented(options: Tab.allCases, selection: $tab, label: { $0.rawValue })
                .padding(Spacing.screenMargin)

            Rectangle().fill(Color.line).frame(height: 1)

            switch tab {
            case .tasks:
                taskList
            case .changes:
                changeList
            case .live:
                liveSession
            }
        }
        .background(Color.appBackground.ignoresSafeArea())
    }

    private var taskList: some View {
        ThemedScroll {
            if viewModel.tasks.isEmpty {
                Text("No completed tasks yet")
                    .font(.uiBody)
                    .foregroundStyle(Color.textSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, Spacing.xl)
            } else {
                ThemedSection {
                    ForEach(Array(viewModel.tasks.enumerated()), id: \.element.id) { index, task in
                        if index > 0 { ThemedDivider() }
                        ThemedRow {
                            VStack(alignment: .leading, spacing: Spacing.xs) {
                                Text(task.title).font(.uiBody).foregroundStyle(Color.textPrimary)
                                Text(task.status).font(.captionText).foregroundStyle(Color.textSecondary)
                            }
                        }
                    }
                }
            }
        }
        .task { await viewModel.loadRecentTasks() }
        .refreshable { await viewModel.loadRecentTasks() }
    }

    private var changeList: some View {
        ThemedScroll {
            if viewModel.commits.isEmpty {
                Text("No commits found")
                    .font(.uiBody)
                    .foregroundStyle(Color.textSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, Spacing.xl)
            } else {
                ThemedSection {
                    ForEach(Array(viewModel.commits.enumerated()), id: \.element.id) { index, commit in
                        if index > 0 { ThemedDivider() }
                        ThemedRow {
                            VStack(alignment: .leading, spacing: Spacing.xs) {
                                Text(commit.subject).font(.uiBody).foregroundStyle(Color.textPrimary)
                                Text("\(commit.shortHash) \u{00B7} \(commit.author)").font(.captionText).foregroundStyle(Color.textSecondary)
                            }
                        }
                    }
                }
            }
        }
        .task { await viewModel.loadRecentChanges() }
        .refreshable { await viewModel.loadRecentChanges() }
    }

    private var liveSession: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(viewModel.outputLines.enumerated()), id: \.offset) { index, line in
                            Text(line)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(Color.textPrimary)
                                .id(index)
                        }
                    }
                    .padding(Spacing.s)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: viewModel.outputLines.count) { _, _ in
                    guard let lastIndex = viewModel.outputLines.indices.last else { return }
                    withAnimation { proxy.scrollTo(lastIndex, anchor: .bottom) }
                }
            }
            .background(Color.cardBackground)

            Rectangle().fill(Color.line).frame(height: 1)

            HStack(spacing: Spacing.s) {
                if !viewModel.isStreamConnected {
                    HermesButton(title: "Start Hermes session", filled: true) {
                        Task { await viewModel.startHermesSession() }
                    }
                } else {
                    TextField("Type input\u{2026}", text: $inputText)
                        .padding(Spacing.s)
                        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous).strokeBorder(Color.line, lineWidth: 1))
                        .onSubmit { sendInput() }
                    HermesButton(title: "Send", filled: true, disabled: inputText.isEmpty) { sendInput() }
                        .fixedSize()
                }
            }
            .padding(Spacing.screenMargin)
        }
        .background(Color.appBackground.ignoresSafeArea())
        .onDisappear { viewModel.disconnectStream() }
    }

    private func sendInput() {
        let text = inputText
        inputText = ""
        Task { await viewModel.sendInput(text) }
    }
}

/// The unpaired-state form: gateway URL + one-time pairing code.
private struct PairingFormView: View {

    @ObservedObject var viewModel: HermesBridgeViewModel
    @State private var baseURLString = ""
    @State private var code = ""
    @State private var deviceName: String = {
        #if canImport(UIKit)
        UIDevice.current.name
        #else
        Host.current().localizedName ?? "Mac"
        #endif
    }()
    @State private var isPairing = false

    var body: some View {
        ThemedScroll {
            ThemedSection(header: "Gateway") {
                ThemedRow {
                    TextField("https://your-server:8787", text: $baseURLString)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                ThemedDivider()
                ThemedRow {
                    TextField("6-digit pairing code", text: $code)
                        .keyboardType(.numberPad)
                }
                ThemedDivider()
                ThemedRow {
                    TextField("Device name", text: $deviceName)
                }
            }

            if let errorMessage = viewModel.errorMessage {
                ThemedSection {
                    ThemedRow {
                        Text(errorMessage).foregroundStyle(Color.danger)
                    }
                }
            }

            ThemedSection(footer: "Run `npm run pair` on the gateway host, then enter the code within 5 minutes.") {
                Button {
                    Task {
                        isPairing = true
                        await viewModel.pair(baseURLString: baseURLString, code: code, deviceName: deviceName)
                        isPairing = false
                    }
                } label: {
                    ThemedRow {
                        Group {
                            if isPairing {
                                ProgressView().tint(Color.accentWarm)
                            } else {
                                Text("Pair").foregroundStyle(Color.accentText)
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.plain)
                .disabled(baseURLString.isEmpty || code.isEmpty || isPairing)
            }
        }
        .tint(Color.accentWarm)
    }
}

/// Themed segmented control (RoundedRectangle, theme tokens), private to this debug panel.
private struct HermesSegmented<T: Hashable>: View {
    let options: [T]
    @Binding var selection: T
    let label: (T) -> String

    var body: some View {
        HStack(spacing: Spacing.xs) {
            ForEach(options, id: \.self) { option in
                let selected = option == selection
                Button { selection = option } label: {
                    Text(label(option))
                        .font(.uiBody.weight(selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.onAccent : Color.textPrimary)
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .background(selected ? Color.accentWarm : Color.clear,
                                    in: RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(Spacing.xs)
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous).strokeBorder(Color.line, lineWidth: 1))
    }
}

private struct HermesButton: View {
    let title: String
    var filled = false
    var disabled = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.uiBody.weight(.semibold))
                .foregroundStyle(filled ? Color.onAccent : Color.accentText)
                .frame(maxWidth: .infinity, minHeight: 44)
                .padding(.horizontal, Spacing.m)
                .background(filled ? Color.accentWarm : Color.clear,
                            in: RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous))
        }
        .buttonStyle(.plain)
        .opacity(disabled ? 0.4 : 1)
        .disabled(disabled)
    }
}
