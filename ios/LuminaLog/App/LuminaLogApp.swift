import SwiftUI
import FluidAudio
import OSLog
import CryptoKit
import FirebaseCore
#if !os(visionOS)
import GoogleSignIn
#endif

@main
struct LuminaLogApp: App {

    #if os(visionOS)
    @StateObject private var space = JournalSpace()
    #endif
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var services: AppServices
    @StateObject private var session: SessionStore

    /// Mirrors `OnboardingStore`'s completion flag so the gate re-renders the
    /// moment onboarding finishes (it writes the same UserDefaults key).
    @AppStorage(OnboardingStore.completedKey) private var onboardingCompleted: Bool = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var foregroundStart: Date?
    /// Set when the one-time ZK migration prompt (phase 1d, `DevFlags.zkMigration`,
    /// OFF by default) needs to run for the signed-in user; presented as a
    /// full-screen cover over `RootView`. Temporary, deleted after the cutover.
    @State private var migrationPresentation: ZKMigrationPresentation?

    private var needsOnboarding: Bool {
        #if os(visionOS) && DEBUG
        false
        #else
        !onboardingCompleted
        #endif
    }

    /// Shared onboarding store: the gate reads/writes the flag and the buffered
    /// draft; SessionStore reads the same draft to merge it after sign-in.
    private let onboardingStore = OnboardingStore()

    init() {
        // FluidAudio info logs include transcription and synthesis input.
        AppLogger.minimumLevel = .warning
        AppLogger.mirrorsToConsole = false
        PersonalCallVoice.removeInterruptedRecordings()
        let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "startup")
        // Clear data this version no longer writes (speech history audio copies,
        // the chat model from builds that ran models on the phone).
        Task.detached(priority: .utility) {
            let freed = LocalStorageInventory.live().purgeRetired()
            if freed > 0 { logger.info("storage: removed \(freed, privacy: .public) bytes of retired data") }
        }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-diagnose-recent-transcripts") { UIApplication.shared.isIdleTimerDisabled = true }
        #endif

        // Zero-knowledge is the ONLY architecture: the client always decrypts locally
        // and the server holds no key (the legacy server-decrypt path was deleted at the
        // Phase-3 cutover, see ADR-0073). So the Model-1 (ZK) path is the default for
        // EVERY build; the non-ZK path no longer exists on the server.
        // Remove a persisted legacy override too: registration alone does not
        // override a stored false, but the server no longer supports that path.
        UserDefaults.standard.removeObject(forKey: DevFlags.aiModel1Key)
        UserDefaults.standard.register(defaults: [DevFlags.aiModel1Key: true])
        UserDefaults.standard.register(defaults: [DevFlags.userFactsKey: true])

        #if DEBUG
        // Use the real paywall and credit gates by default on test devices.
        // Developer bypass tools require an explicit local opt-in in Debug.
        UserDefaults.standard.register(defaults: [DevFlags.devModeKey: false])
        // Life Story Interview: visible in debug builds until it is device-tested.
        UserDefaults.standard.register(defaults: [DevFlags.lifeInterviewKey: true])
        #endif

        // Upgrade the legacy `ll-theme-mode` / `ll-force-dark` settings to the
        // appearance store before any view reads a colour; runs at most once.
        AppearanceMigration.runIfNeeded()

        // DEBUG-only UI-review screenshot mode: no Firebase, no analytics, mock services.
        #if DEBUG
        let screenshotMode = ScreenshotMode.isEnabled
        #else
        let screenshotMode = false
        #endif

        if !screenshotMode {
            FirebaseApp.configure()
            logger.info("Firebase configured.")

            // Product analytics. Inert unless POSTHOG_API_KEY is configured, and it
            // sends only the closed AnalyticsEvent list, always through our own API.
            Analytics.start()
        }

        // Built after Firebase is configured; SessionStore shares the same
        // service instances so auth state, profile, and subscription identity
        // stay consistent across the app.
        let services = screenshotMode ? AppServices.mocks(signedIn: true) : AppServices.live()
        PersonalCallVoice.services = services
        if !screenshotMode { JournalUploadRefresh.register(services: services) }
        let onboarding = onboardingStore
        _services = StateObject(wrappedValue: services)
        _session = StateObject(wrappedValue: SessionStore(
            auth: services.auth,
            keys: services.keys,
            keyEnrollment: services.keyEnrollment,
            profiles: services.profiles,
            subscriptions: services.subscriptions,
            onboarding: onboarding,
            consentService: services.consentService,
            changeConversationAccount: { uid in
                services.voice.invalidateAccount()
                services.speech.stopLiveTranscription()
            }
        ))
    }

    var body: some Scene {
        WindowGroup {
            appWindow
                #if os(visionOS)
                .environmentObject(space)
                #endif
        }
        #if os(visionOS)
        ImmersiveSpace(id: "journal-space") {
            JournalSpaceView(space: space)
        }.immersionStyle(selection: .constant(.mixed), in: .mixed)
        #endif
    }

    @ViewBuilder private var appWindow: some View {
            #if DEBUG
            if ScreenshotMode.isEnabled {
                ScreenshotHost()
                    .environmentObject(services)
                    .environmentObject(session)
                    .environment(\.allowanceService, services.allowance)
                    .tint(.accentWarm)
            } else {
                liveContent
            }
            #else
            liveContent
            #endif
    }

    #if DEBUG
    @MainActor private func reportRecentTranscripts(stage: String) async {
        do {
            let entries = try await services.journals.entries(after: nil, limit: 4)
            for (index, entry) in entries.enumerated() {
                let duration = entry.media.compactMap(\.durationSec).filter { $0.isFinite && $0 > 0 }.reduce(0, +)
                print("JOURNAL_DIAG stage=\(stage) rank=\(index + 1) type=\(entry.type.rawValue) duration=\(Int(duration)) words=\(WordCount.of(entry.content)) transcript=\(entry.transcriptStatus?.rawValue ?? "none") needs=\(TranscriptRecoverer.needsTranscript(entry))")
            }
        } catch { print("JOURNAL_DIAG stage=\(stage) fetch_failed") }
    }
    #endif

    @ViewBuilder
    private var liveContent: some View {
            Group {
                switch session.state {
                case .loading:
                    SplashView()
                case .signedOut:
                    // New users walk onboarding first; once completed (or for a
                    // returning user who has finished it) we route to sign-in.
                    if !needsOnboarding {
                        SignInView()
                    } else {
                        OnboardingView(
                            store: onboardingStore,
                            speech: services.speech,
                            onComplete: { onboardingCompleted = true }
                        )
                    }
                case .signedIn(let uid):
                    if needsOnboarding {
                        // Signed in but onboarding not yet done (new user who
                        // signed in before completing the pre-auth flow, or
                        // reinstall). Merge the draft into their profile when
                        // they finish.
                        OnboardingView(
                            store: onboardingStore,
                            speech: services.speech,
                            onComplete: {
                                onboardingCompleted = true
                                Task { await session.mergeOnboardingDraft() }
                            }
                        )
                    } else {
                        // AI-data-sharing consent gate (App Store 5.1.1/5.1.2):
                        // blocks the signed-in app until consent is recorded AND
                        // synced to the server. New users pass instantly (consent
                        // was recorded in onboarding); already-onboarded users see
                        // `AIConsentView` once.
                        //
                        // Hard paywall: Pro is required to use the app. The gate
                        // renders RootView only once the entitlement resolves to pro.
                        // Re-key the whole shell per uid: repository streams capture
                        // the user at creation, so all tab content must be rebuilt
                        // when the signed-in user changes.
                        // Encryption-key gate FIRST: without a DEK every content
                        // path fails closed, so a keyless account would otherwise
                        // render a normal-looking but permanently empty app
                        // (ADR-0114). New accounts enroll here; returning users
                        // pass straight through.
                        KeyGate(
                            enrollment: services.keyEnrollment,
                            userId: uid,
                            wallet: services.wallet,
                            eoaTransport: services.eoaWrapTransport,
                            onUnlock: { await session.keyDidUnlock() },
                            onSignOut: { try? services.auth.signOut() }
                        ) {
                            ConsentGate(store: services.consentStore, service: services.consentService) {
                                // Subscription changes must never unmount a journal or interrupt a recording.
                                RootView()
                                    .id(uid)
                                    // One-time server-RAG migration: ship the local corpus
                                    // to the server index after key unlock and AI consent
                                    // have both passed. Resumable and a no-op once latched.
                                    .task(id: uid) {
                                        await services.migrateServerIndexIfNeeded()
                                    }
                                    .modifier(VaultMigrationHost(
                                        model: services.vaultMigration, uid: uid,
                                        resolver: services.vaultRouter?.resolver,
                                        signOut: { try? services.auth.signOut() }
                                    ))
                            }
                            // Resume after key unlock, even while another gate is visible.
                            .task(id: uid) {
                                await services.entryProcessor.resumePendingJobs()
                                if await services.allowsLegacyScan() { await services.entryProcessor.sweepStuckEntries() }
                            }
                        }
                        .id(uid)
                        // Existing transcript and AI maintenance for the signed-in user.
                        .task(id: uid) {
                            guard await services.allowsLegacyScan() else { return }
                            // Re-transcribe any voice/video entry whose transcript
                            // failed or came back degenerate (from the durable S3
                            // audio) and refresh its derived AI. Runs after the sweep
                            // so freshly-stranded entries are eligible too.
                            #if DEBUG
                            if ProcessInfo.processInfo.arguments.contains("-diagnose-recent-transcripts") {
                                await reportRecentTranscripts(stage: "before")
                                Task { @MainActor in
                                    while !Task.isCancelled {
                                        try? await Task.sleep(nanoseconds: 30_000_000_000)
                                        if Task.isCancelled { return }
                                        await reportRecentTranscripts(stage: "progress")
                                    }
                                }
                            }
                            #endif
                            await services.transcriptBackfiller.backfill()
                            #if DEBUG
                            if ProcessInfo.processInfo.arguments.contains("-diagnose-recent-transcripts") { await reportRecentTranscripts(stage: "after") }
                            #endif
                            // Safety net for headless entry-AI: generate summary/
                            // insights/prompts for any entry that has content but is
                            // still missing them (e.g. generation was interrupted by an
                            // app close, or predates the at-save pipeline). Runs LAST so
                            // transcript recovery + its own AI regen finish first and
                            // this only mops up whatever is still missing.
                            await services.entryAIGenerator.sweep()
                            // Bounded cognitive-map backfill for the most recent
                            // entries. Capped (see `mapBackfillLimit`) because a
                            // blanket sweep over a large corpus would fire three model
                            // calls per entry on first launch; older entries map on
                            // demand when their Map tab is first opened.
                            await services.entryAIGenerator.sweepMaps()
                        }
                        // Keep today's daily-goal progress reconciled
                        // from the entries created today (self-healing across
                        // transcript retries, edits, and deletes). Runs for the
                        // whole signed-in session; torn down when uid changes.
                        .task(id: uid) {
                            await services.dailyGoalReconciler.run()
                        }
                        // One-time ZK migration check (phase 1d). No-ops unless
                        // `DevFlags.zkMigration` is ON; see `checkZKMigration`.
                        .task(id: uid) {
                            await checkZKMigration(uid: uid)
                        }
                        .fullScreenCover(item: $migrationPresentation) { presentation in
                            if let migrator = services.keyMigrator {
                                ZKMigrationView(
                                    userId: presentation.userId,
                                    dek: presentation.dek,
                                    migrator: migrator,
                                    onDone: { migrationPresentation = nil }
                                )
                            }
                        }
                    }
                }
            }
            .onAppear {
                // Forward the system's background-URLSession completion handler
                // (delivered to AppDelegate when iOS relaunches us for finished
                // uploads) to the live transport so it can call it once all
                // delegate events are drained. Set here (not in init) because the
                // delegate adaptor isn't accessible until the scene is built.
                appDelegate.onBackgroundURLSessionEvents = { [services] handler in
                    services.uploadTransport?.backgroundCompletionHandler = handler
                }
            }
            .environmentObject(services)
            .environmentObject(session)
            .environment(\.allowanceService, services.allowance)
            .tint(.accentWarm)
            .appearanceRoot()
            .onOpenURL { url in
                if !MirrorRouter.shared.openWidget(url) {
                    #if !os(visionOS)
                    _ = GIDSignIn.sharedInstance.handle(url)
                    #endif
                }
            }
            .onChange(of: session.state) { previous, _ in
                #if os(visionOS)
                space.content = nil
                #endif
                if case .signedIn(let uid) = previous {
                    MirrorWidgetSync.clear()
                    services.releaseLifeStoryReader(owner: uid)
                }
                if case .signedIn(let uid) = session.state,
                   let owner = UserDefaults.standard.string(forKey: MirrorWidgetSync.preference), owner != uid {
                    MirrorWidgetSync.clear()
                }
            }
            .onChange(of: scenePhase) { _, newPhase in
                switch newPhase {
                case .active:
                    foregroundStart = Date()
                    if case .signedIn = session.state {
                        Task { await services.entryProcessor.resumePendingJobs() }
                    }
                    // Every foreground, not only cold launch: the question this
                    // answers is "did the installer come back", and a
                    // cold-launch-only count answers it badly.
                    Analytics.capture(.appOpened)
                case .background:
                    #if os(visionOS)
                    space.content = nil
                    #endif
                    guard let start = foregroundStart else { return }
                    foregroundStart = nil
                    let minutes = max(1, Int(Date().timeIntervalSince(start) / 60))
                    Task { try? await services.profiles.recordTimeSpent(minutes: minutes) }
                default:
                    break
                }
            }
    }

    // MARK: - ZK migration (phase 1d, temporary, deleted after cutover)

    /// Decides whether to present `ZKMigrationView` for the signed-in user and,
    /// if so, arms `migrationPresentation`. A no-op whenever `DevFlags.zkMigration`
    /// is OFF (the default), so this changes nothing in production.
    @MainActor
    private func checkZKMigration(uid: String) async {
        guard DevFlags.zkMigration else { return }
        guard let dek = services.keys.currentDataKey else { return }
        guard let transport = services.keyMigrationTransport else { return }

        let hasServerWraps: Bool
        do {
            hasServerWraps = try await transport.fetchWraps() != nil
        } catch {
            // Unknown state (e.g. offline), fail closed and don't prompt; the
            // check re-runs next launch/foreground via the `.task(id: uid)`.
            return
        }

        let locallyMarkedDone = ZKMigrationLocalMark.isDone(userId: uid)
        guard ZKMigrationGate.shouldPrompt(
            flagOn: DevFlags.zkMigration,
            userId: uid,
            hasServerWraps: hasServerWraps,
            locallyMarkedDone: locallyMarkedDone
        ) else { return }

        migrationPresentation = ZKMigrationPresentation(userId: uid, dek: dek)
    }
}

/// Identifies the signed-in user + their DEK for the `ZKMigrationView`
/// full-screen cover. Temporary, deleted with the rest of the phase-1d
/// migration path after the one-time cutover.
private struct ZKMigrationPresentation: Identifiable {
    var id: String { userId }
    let userId: String
    let dek: SymmetricKey
}

/// Minimal splash shown while the first auth-state emission is in flight.
///
/// Deliberately ink in both appearances: the Argo emblem is a dark-surface
/// asset (its gold wordmark has no contrast on warm paper), and matching
/// `LaunchBackground` means the system launch screen hands over to this view
/// with no flash.
struct SplashView: View {
    var body: some View {
        ZStack {
            Color("LaunchBackground")
                .ignoresSafeArea()
            Image("ArgoEmblem")
                .resizable()
                .scaledToFit()
                .frame(width: 200)
                .accessibilityLabel("Argo")
        }
    }
}
