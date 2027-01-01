#if DEBUG
import CryptoKit
import SwiftUI

/// DEBUG-only screenshot mode for the UI-review pipeline (the `ios-screenshots`
/// vault skill). Compiled out of release builds.
///
/// Launch with `-argo-shots -shot-route <id>` and the app skips Firebase,
/// the key / consent / paywall gates and the network: it wires `AppServices.mocks()`
/// (seeded `MockData`) and renders exactly one screen, named by the route id.
/// Optional: `-shot-dark` forces dark mode.
///
/// Route ids are the `ID` column of `Areas/argo/argo-apps/argo/ui-review/screens.md`;
/// keep both in step when a screen is added.
enum ScreenshotMode {

    static var isEnabled: Bool {
        CommandLine.arguments.contains("-argo-shots")
    }

    /// Value following `-shot-route`, e.g. `home` or `entry-detail-main`.
    static var route: String {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "-shot-route"), i + 1 < args.count else { return "home" }
        return args[i + 1]
    }

    static var forceDark: Bool { CommandLine.arguments.contains("-shot-dark") }

    /// Optional appearance arguments: `-shot-theme <id>`, `-shot-density compact|default|comfortable`,
    /// `-shot-corners square|default|soft`, `-shot-text 1...5`. Applied to the shared store.
    static func applyAppearanceArguments() {
        let args = CommandLine.arguments
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        let store = AppearanceStore.shared
        if let id = value("-shot-theme") { store.followSystem = false; store.themeId = id }
        if let d = value("-shot-density").flatMap(AppearanceDensity.init(rawValue:)) { store.density = d }
        if let c = value("-shot-corners").flatMap(AppearanceCorners.init(rawValue:)) { store.corners = c }
        if let t = value("-shot-text").flatMap(Int.init) { store.textStep = t }
    }
}

/// Renders one screen for the current `-shot-route`.
struct ScreenshotHost: View {

    @EnvironmentObject private var services: AppServices
    @StateObject private var chrome = AppChrome()
    @StateObject private var reminders = ReminderCoordinator()
    @State private var tab: AppTab = .home
    private let onboardingStore = OnboardingStore()

    /// Demo search service for the `search-*` routes, fed with fixture entries.
    private static func searchDemoAI(for route: String) -> AIService {
        let ai = MockAIService(generationDelay: 0)
        let results = MockData.journalEntries.prefix(6).enumerated().map { index, entry in
            SearchResult(
                journalId: entry.id, title: entry.title, type: entry.type,
                date: ISO8601DateFormatter().string(from: entry.createdAt).prefix(10).description,
                snippet: String(entry.content.prefix(200)), score: 1 - Double(index) * 0.1
            )
        }
        switch route {
        case "search-results": ai.searchOutcome = .success(JournalSearchOutcome(results: results))
        case "search-incomplete": ai.searchOutcome = .success(JournalSearchOutcome(results: results, indexComplete: false))
        case "search-unavailable": ai.searchOutcome = .failure(.unavailable)
        case "search-consent": ai.searchOutcome = .failure(.consentRequired)
        case "search-plan": ai.searchOutcome = .failure(.planRequired)
        default: ai.searchOutcome = nil
        }
        return ai
    }

    /// Menu > Storage with a synthetic sync state of a portable-vault account.
    private func vaultMigration(_ state: VaultMigrationModel.State) -> some View {
        VaultMigrationSheet(model: VaultMigrationModel(state: state)) {}
    }

    private func storageSync(_ display: VaultSyncDisplay) -> some View {
        NavigationStack { StorageSettingsView(sync: VaultSyncStatusModel(display: display)) }
    }

    var body: some View {
        ZStack {
            Color.appBackground.ignoresSafeArea()
            do {
                if MockData.requestedFixtureUnavailable {
                ContentUnavailableView("Demo fixture unavailable", systemImage: "doc.badge.ellipsis",
                                       description: Text("Import a compatible fixture into this simulator and relaunch."))
            } else {
                content(for: ScreenshotMode.route)
            }
            }
        }
        .environmentObject(chrome)
        .environmentObject(reminders)
        .appearanceRoot()
        .onAppear {
            // Colours come from the store, so tell it the forced scheme.
            if ScreenshotMode.forceDark { AppearanceStore.shared.systemIsDark = true }
            ScreenshotMode.applyAppearanceArguments()
            if ["settings", "daily-report"].contains(ScreenshotMode.route),
               let history = services.dailyReports as? MockDailyReportRepository {
                history.storedHistory = [Self.artHistory().stored].compactMap { $0 }
            }
        }
    }

    /// Memory view model over `MockData.userFacts`; `load` runs `start()` so the detail page has data.
    private static func mockFactsViewModel(_ services: AppServices, load: Bool = false) -> UserFactsViewModel {
        let vm = UserFactsViewModel(
            repository: InMemoryUserFactRepository(MockData.userFacts),
            loadEntries: { MockData.journalEntries },
            hasConsent: { true },
            reconcile: { 0 }
        )
        if load { Task { await vm.start() } }
        return vm
    }

    private static func mockRecoveryViewModel(_ services: AppServices) -> RecordingsRecoveryViewModel {
        let vm = RecordingsRecoveryViewModel(
            inventory: RecordingInventory(drafts: services.drafts, uploads: services.uploads),
            drafts: services.drafts, processor: services.entryProcessor)
        let now = Date()
        func row(_ id: String, _ kind: RecoverableRecording.Kind, _ status: RecoverableRecording.Status, _ title: String, _ ago: Double) -> RecoverableRecording {
            RecoverableRecording(id: id, draftId: id, kind: kind, fileURL: URL(fileURLWithPath: "/tmp/\(id).m4a"),
                                 segmentURLs: [], durationSec: 184, sizeBytes: 2_400_000,
                                 createdAt: now.addingTimeInterval(-ago), title: title, status: status)
        }
        vm.seedForScreenshot([
            row("a/1", .audio, .uploadFailed, "Morning walk thoughts", 3600),
            row("b/2", .video, .unsaved, "Notes after the call", 86400),
            row("c/3", .audio, .awaitingUpload, "Evening wrap-up", 7200),
        ])
        return vm
    }

    private static func callTranscriptPreview() -> VoiceCallViewModel {
        let vm = VoiceCallViewModel.preview()
        let messages = [
            ChatMessage(role: .assistant, text: "What would you like to reflect on today?"),
            ChatMessage(role: .user, text: "I practised piano at Cedar Park for seventeen minutes."),
            ChatMessage(role: .assistant, text: "What felt different about practising outside?", promptDetails:
                MockData.demoPrompt("I practised piano at Cedar Park for seventeen minutes.", excerpt: "I enjoy practising outdoors.")),
            ChatMessage(role: .user, text: "I felt less distracted and found it easier to slow down."),
            ChatMessage(role: .assistant, text: "Would you like to make that part of your next practice?"),
        ]
        vm.setPreviewState(phase: .active, transcript: messages, elapsedSeconds: 83, displayMode: .transcript,
                           chat: Chat(id: "preview-call", userId: MockData.userId, kind: .voice))
        // Reuse the synthetic call route for contrast checks of every phase.
        let args = CommandLine.arguments
        if let index = args.firstIndex(of: "-shot-call-state"), index + 1 < args.count {
            switch args[index + 1] {
            case "connecting": vm.setPreviewState(phase: .connecting)
            case "failed": vm.setPreviewState(phase: .failed(message: "Unable to connect. Please try again."))
            case "ended": vm.setPreviewState(phase: .ended(reason: nil), chat: vm.chat)
            case "thinking", "listening":
                CallVoicePreference.shared.reportEffective(.device)
                CallVoicePreference.shared.reportRecognition(hosted: false)
                vm.setPreviewState(phase: .active, speakingState: args[index + 1] == "thinking" ? .thinking : .listening,
                                   transcript: messages, elapsedSeconds: 86, displayMode: .transcript, chat: vm.chat)
            case "muted": vm.toggleMute()
            default: break
            }
        }
        vm.disableStartForPreviews()
        return vm
    }

    private static var mockInfoRequest: InfoRequest {
        InfoRequest(
            id: "demo-request",
            sender: InfoRequestSender(address: "0x1234567890abcdef1234567890abcdef12345678", ens: "alpha.eth",
                                      name: "Agent Alpha", description: "Coordinator agent"),
            reason: "Needs your daily journal summary to plan tomorrow.",
            questions: ["What was your focus today?", "Anything blocking you this week?"],
            webhookHost: "https://example.com",
            createdAt: Date().addingTimeInterval(-3600), expiresAt: Date().addingTimeInterval(86400))
    }

    private let noPrompt: (CreateEntryRequest) -> Void = { _ in }

    @ViewBuilder
    private func content(for route: String) -> some View {
        switch route {

        // MARK: Onboarding and auth
        case "onboarding":
            OnboardingView(store: onboardingStore, speech: services.speech, onComplete: {})
        case "sign-in":
            SignInView()
        case "ai-consent":
            AIConsentView(onAgree: {})

        // MARK: Tabs
        case "home": tabShell(.home)
        case "journal-list": tabShell(.journal)
        case "art": ArtFeedView(repository: Self.artHistory(), onClose: {})
        case "chat-list": tabShell(.chats)
        case "settings": tabShell(.settings)
        case "reflection-cards":
            HStack(spacing: Spacing.s) {
                ReflectionThumbnailCard(report: .init(date: "2026-06-22", findings: "", gem: "", emotionSummary: "", totalWords: 847, streakCount: 14, emotions: [.init(name: "Calm", score: 0.72)]), badge: "NEW")
                PendingReflectionCard(date: "2026-06-21", badge: nil)
            }
        case "appearance": NavigationStack { AppearanceSettingsView() }
        case "storage-sync-synced": storageSync(.synced)
        case "storage-sync-waiting": storageSync(.waiting(count: 3))
        case "storage-sync-paused":
            storageSync(VaultSyncDisplay.from(VaultSyncStatus(phase: .blocked, block: .writesPaused, pending: 2)))
        case "storage-sync-update":
            storageSync(VaultSyncDisplay.from(VaultSyncStatus(phase: .blocked, block: .clientUpdateRequired, pending: 1)))
        case "storage-sync-changed": storageSync(.storageChanged(count: 1))
        case "storage-sync-unavailable": storageSync(.unavailable)
        case "vault-migration-offer": vaultMigration(.offer)
        case "vault-migration-progress":
            vaultMigration(.running(VaultMigrationRun(state: "running", stage: "copying_entries", done: 120, total: 340)))
        case "vault-migration-done": vaultMigration(.done)
        case "vault-migration-failed":
            vaultMigration(.failed("3 entries could not be read, so the move was stopped."))

        // MARK: Journal entries
        case "entry-detail-main": entry("demo-entry-01", tab: .main)
        case "entry-detail-insights": entry("demo-entry-01", tab: .insights)
        case "entry-detail-prompts": entry("demo-entry-01", tab: .prompts)
        case "entry-detail-voice": entry("demo-entry-02", tab: .main)
        case "entry-detail-image": entry("demo-entry-04", tab: .main)
        case "entry-detail-hand": entry("demo-entry-hand", tab: .main)
        case "entry-detail-video": entry("demo-entry-06", tab: .main)
        case "create-entry":
            CreateEntryView(request: CreateEntryRequest(promptText: MockData.cannedDailyPrompt), services: services)
        case "recording-overlay":
            ZStack(alignment: .bottom) {
                Color.appBackground.ignoresSafeArea()
                RecordingOverlayView(recorder: RecordingSession(), onStop: {}).statusBarHidden()
            }
        case "search":
            SearchView(ai: services.ai, journals: services.journals, profiles: services.profiles,
                       media: services.media, onPrompt: noPrompt)
        case "search-results", "search-incomplete", "search-empty", "search-unavailable",
             "search-consent", "search-plan":
            SearchView(ai: Self.searchDemoAI(for: ScreenshotMode.route), journals: services.journals,
                       profiles: services.profiles, media: services.media, onPrompt: noPrompt,
                       initialQuery: "feeling calmer after walks")

        // MARK: Chats and calls
        case "chat-text":
            NavigationStack {
                ChatView(chatId: "demo-chat-01", kind: .text, title: "Chat",
                         chats: services.chats, ai: services.ai, speech: services.speech)
            }
        case "voice-call":
            VoiceCallView(voice: services.voice, chats: services.chats, credits: services.credits,
                          onViewTranscript: { _ in })
        case "voice-call-warming":
            VoiceCallView(previewViewModel: Self.callTranscriptPreview())
                .onAppear { CallVoicePreference.shared.beginWarmup(.heart) }
        case "prepare-calls":
            NavigationStack {
                ThemedScroll {
                    ThemedSection(header: "Settings") { PrepareCallsRow() }
                }
                .navigationTitle("Menu")
            }
        case "voice-call-messages":
            VoiceCallView(previewViewModel: Self.callTranscriptPreview())
        case "voice-call-detail":
            NavigationStack {
                VoiceCallDetailView(chatId: "demo-chat-02", repository: services.chats,
                                    media: services.media)
            }
        case "call-voice-picker":
            NavigationStack { CallVoiceSelectionView(inCall: false) }

        // MARK: Insights and story
        case "insights":
            NavigationStack { InsightsView(journals: services.journals) }
        case "constellation":
            NavigationStack {
                JournalConstellationView(journals: services.journals, profiles: services.profiles,
                                         ai: services.ai, media: services.media, onPrompt: noPrompt)
            }
        case "mirror-detail":
            NavigationStack { MirrorDetailView(id: "demo-mirror", repository: services.encouragements) }
        case "life-story":
            NavigationStack { LifeStoryScreenshot(services: services) }
        case "daily-report":
            NavigationStack {
                DailyInsightsReportView(ai: services.ai, reports: services.dailyReports, date: nil,
                                        failedReports: services.failedReports, initialForce: true)
            }

        // MARK: Settings and account
        case "profile-edit":
            NavigationStack {
                ProfileEditView(viewModel: ProfileEditViewModel(
                    profiles: services.profiles, media: services.media, speech: services.speech))
            }
        case "config-settings":
            NavigationStack { ConfigSettingsView(profile: MockData.profile, profiles: services.profiles) }
        case "credits":
            NavigationStack { CreditsView(credits: services.credits) }
        case "user-facts":
            NavigationStack {
                UserFactsView(viewModel: Self.mockFactsViewModel(services))
            }
        case "user-fact-detail":
            NavigationStack {
                UserFactDetailView(factId: "demo-fact-01", viewModel: Self.mockFactsViewModel(services, load: true))
            }
        case "inbox":
            NavigationStack { InboxListView(viewModel: InboxViewModel(inboxService: services.inboxService)) }
        case "daily-messages":
            NavigationStack { DailyMessagesHistoryView(repository: services.encouragements) }
        case "profile":
            NavigationStack {
                ProfileDetailView(viewModel: ProfileViewModel(
                    auth: services.auth, profiles: services.profiles, subscriptions: services.subscriptions,
                    credits: services.credits, media: services.media, speech: services.speech))
            }
        case "leaderboard":
            NavigationStack {
                LeaderboardView(service: services.leaderboard, currentUserId: MockData.userId)
            }


        // MARK: p2-a routes
        case "argo-speech":
            NavigationStack { ArgoSpeechSettingsView(auth: services.auth) }
        case "paywall":
            SubscriptionPaywall()
        case "recordings-recovery":
            NavigationStack {
                RecordingsRecoveryView(viewModel: Self.mockRecoveryViewModel(services), onResumeDraft: { _ in })
            }
        case "recovery-code-display":
            RecoveryCodeDisplayView(code: "ABCD-EFGH-JKLM-NPQR-STUV-WXYZ-2345-6789", onContinue: {})
        case "recovery-code-entry":
            RecoveryCodeEntryView(failedAttempt: true, isSubmitting: false, onSubmit: { _ in }, onSignOut: {}, onUseWalletInstead: {})
        case "wallet-unlock":
            WalletUnlockView(failedAttempt: false, isSubmitting: false, onUnlock: {}, onUseRecoveryCodeInstead: {}, onSignOut: {})
        case "soul-consent":
            SoulConsentStep(firstName: "Konrad", onDecision: { _ in })
        // MARK: p2-b routes
        case "entry-detail-more": entry("demo-entry-01", tab: .more)
        case "entry-detail-related": entry("demo-entry-01", tab: .related)
        case "entry-options":
            EntryOptionsView(
                entry: MockData.journalEntries.first(where: { $0.id == "demo-entry-01" }) ?? MockData.journalEntries[0],
                onEdit: {}, onDelete: {})
        case "entry-edit":
            EntryEditView(
                entry: MockData.journalEntries.first(where: { $0.id == "demo-entry-04" }) ?? MockData.journalEntries[0],
                journals: services.journals, profiles: services.profiles, ai: services.ai)
        case "transcript-editor":
            TranscriptEditorView(
                entryId: "demo-entry-04", entryCreatedAt: Date(),
                initialText: MockData.journalEntries.first(where: { $0.id == "demo-entry-04" })?.content ?? "",
                journals: services.journals, profiles: services.profiles, ai: services.ai, media: services.media)
        case "chat-picker":
            ZStack { Color.appBackground.ignoresSafeArea()
                JournalChatPickerSheet(journalTitle: "Morning Reflection") { _ in } }
        case "entry-memories-list":
            NavigationStack {
                EntryMemoriesListView(title: "Memories", entryTitle: "Morning Reflection",
                                      items: MockData.userFacts,
                                      viewModel: Self.mockFactsViewModel(services), onPrompt: noPrompt)
            }
        // MARK: end p2-b routes
        // MARK: p2-c routes
        case "entry-detail-map": entry("demo-entry-01", tab: .map)
        case "cognitive-map-legend":
            NavigationStack { CognitiveMapLegendSheet() }
        case "user-fact-editor":
            UserFactEditorView(title: "Add a memory") { _ in }
        case "user-fact-not-true":
            NotTrueAnymoreSheet(fact: MockData.userFacts[0]) { _ in }
        case "inbox-request":
            NavigationStack {
                RequestDetailView(request: Self.mockInfoRequest,
                                  viewModel: InboxViewModel(inboxService: services.inboxService))
            }
        case "username-edit":
            UsernameEditView(service: services.inboxService, current: "konrad", changedAt: nil, onSaved: { _ in })
        case "archive-list":
            ArchiveListView(entries: [])
        case "constellation-inspector":
            ConstellationInspectorSheet(entryId: "demo-entry-01", journals: services.journals, onOpenEntry: { _ in })
        case "milestone":
            MilestonePopupView(target: 750, onGenerate: {}, onDismiss: {})
        case "hermes-bridge":
            HermesBridgeView(viewModel: HermesBridgeViewModel(service: URLSessionHermesBridgeService(),
                                                             secretStore: ScreenshotSecretStore()))
        // MARK: p2-d routes
        case "chat-journal-cover":
            JournalTextChatCover(
                request: JournalChatRequest(journalId: "demo-entry-01", journalTitle: "Morning pages", kind: .text),
                chats: services.chats, ai: services.ai, speech: services.speech)
        case "key-unlocking": UnlockingView()
        case "key-unlock-failed":
            KeyUnlockFailedView(message: "The network is unreachable. Check your connection and try again.", onRetry: {})
        case "splash": SplashView()

        default:
            VStack(spacing: 12) {
                Text("Unknown screenshot route").font(.headline)
                Text(route).font(.system(.body, design: .monospaced))
            }
        }
    }

    private func entry(_ id: String, tab: JournalDetailTab) -> some View {
        NavigationStack {
            JournalDetailView(
                entryId: id, journals: services.journals, profiles: services.profiles,
                ai: services.ai, media: services.media, onPrompt: noPrompt, initialTab: tab)
        }
    }

    private static func artHistory() -> MockDailyReportRepository {
        let history = MockDailyReportRepository()
        history.stored = DailyInsightsReport(
            id: "demo-art", date: "2026-06-22", findings: "",
            gem: "Piano at dusk\nA sparrow picks up the tune\nI let the note ring",
            emotionSummary: "", totalWords: 847, wordsToday: 211, streakCount: 14,
            emotions: [.init(name: "Calm", score: 0.72), .init(name: "Joy", score: 0.58)])
        return history
    }

    /// A tab's root view above the real bottom bar, mirroring `RootView`.
    @ViewBuilder
    private func tabShell(_ selected: AppTab) -> some View {
        Group {
            switch selected {
            case .home:
                HomeView(
                    speech: services.speech,
                    journals: services.journals, profiles: services.profiles, ai: services.ai,
                    soul: services.soul, media: services.media, dailyReports: services.dailyReports,
                    failedReports: services.failedReports, activity: services.activity,
                    drafts: services.drafts, chats: services.chats, currentUserId: services.auth.currentUserId,
                    onStartJournaling: { _ in }, onShowMore: {},
                    onPrompt: noPrompt, onResumeDraft: { _ in }, onRetryProcessing: { _ in })
            case .journal:
                JournalListView(
                    journals: services.journals, profiles: services.profiles, ai: services.ai,
                    media: services.media, drafts: services.drafts,
                    currentUserId: services.auth.currentUserId,
                    onPrompt: noPrompt, onRetryProcessing: { _ in })
            case .chats:
                ChatListView(
                    chats: services.chats, ai: services.ai, speech: services.speech,
                    voice: services.voice, credits: services.credits,
                    journals: services.journals, profiles: services.profiles, media: services.media)
            case .settings:
                SettingsView(
                    auth: services.auth, profiles: services.profiles,
                    subscriptions: services.subscriptions, credits: services.credits,
                    media: services.media, speech: services.speech, reminders: reminders,
                    leaderboard: services.leaderboard, ai: services.ai, soul: services.soul,
                    encouragements: nil, onResumeDraft: { _ in }, onPrompt: noPrompt)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            AppTabBar(selectedTab: .constant(selected), onCreateTapped: {})
        }
    }
}


/// In-memory secret store for DEBUG screenshot routes.
private final class ScreenshotSecretStore: SecretStore {
    private var items: [String: Data] = [:]
    func data(for account: String) -> Data? { items[account] }
    func set(_ data: Data, for account: String) { items[account] = data }
    func remove(for account: String) { items[account] = nil }
}
#endif
