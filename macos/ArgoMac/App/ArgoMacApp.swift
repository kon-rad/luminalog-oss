import SwiftUI
import OSLog
import CryptoKit
import FirebaseCore
import GoogleSignIn

@main
struct ArgoMacApp: App {

    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var appDelegate
    @StateObject private var services: AppServices
    @StateObject private var session: SessionStore

    @AppStorage(OnboardingStore.completedKey) private var onboardingCompleted: Bool = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var foregroundStart: Date?
    @State private var migrationPresentation: ZKMigrationPresentation?

    private let onboardingStore = OnboardingStore()

    init() {
        let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "startup-mac")
        Task.detached(priority: .utility) {
            let freed = LocalStorageInventory.live().purgeRetired()
            if freed > 0 { logger.info("storage: removed \(freed, privacy: .public) bytes of retired data") }
        }

        // Zero-knowledge is the ONLY architecture across all Argo clients.
        UserDefaults.standard.removeObject(forKey: DevFlags.aiModel1Key)
        UserDefaults.standard.register(defaults: [DevFlags.aiModel1Key: true])
        UserDefaults.standard.register(defaults: [DevFlags.userFactsKey: true])

        #if DEBUG
        UserDefaults.standard.register(defaults: [DevFlags.devModeKey: false])
        UserDefaults.standard.register(defaults: [DevFlags.lifeInterviewKey: true])
        #endif

        AppearanceMigration.runIfNeeded()

        #if DEBUG
        let screenshotMode = ScreenshotMode.isEnabled
        #else
        let screenshotMode = false
        #endif

        let hasFirebaseConfig = Bundle.main.path(forResource: "GoogleService-Info", ofType: "plist") != nil
        let useMocks = screenshotMode || !hasFirebaseConfig

        if !useMocks {
            FirebaseApp.configure()
            logger.info("Firebase configured for macOS.")
            Analytics.start()
        } else {
            logger.notice("Running macOS app in demo/mock mode (screenshotMode=\(screenshotMode), hasFirebaseConfig=\(hasFirebaseConfig)).")
        }

        let services = useMocks ? AppServices.mocks(signedIn: true) : AppServices.live()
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
            changeConversationAccount: { _ in
                services.voice.invalidateAccount()
                services.speech.stopLiveTranscription()
            }
        ))
    }

    var body: some Scene {
        WindowGroup("Argo") {
            #if DEBUG
            if ScreenshotMode.isEnabled {
                ScreenshotHost()
                    .environmentObject(services)
                    .environmentObject(session)
                    .tint(.accentWarm)
                    .frame(minWidth: 900, minHeight: 620)
            } else {
                liveContent
            }
            #else
            liveContent
            #endif
        }
        .defaultSize(width: 1180, height: 780)
        .commands {
            MacCommands()
        }
    }

    @ViewBuilder
    private var liveContent: some View {
        Group {
            switch session.state {
            case .loading:
                SplashView()
            case .signedOut:
                if onboardingCompleted {
                    SignInView()
                        .frame(maxWidth: 460)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.appBackground)
                } else {
                    OnboardingView(
                        store: onboardingStore,
                        speech: services.speech,
                        onComplete: { onboardingCompleted = true }
                    )
                    .frame(maxWidth: 680)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.appBackground)
                }
            case .signedIn(let uid):
                if !onboardingCompleted {
                    OnboardingView(
                        store: onboardingStore,
                        speech: services.speech,
                        onComplete: {
                            onboardingCompleted = true
                            Task { await session.mergeOnboardingDraft() }
                        }
                    )
                    .frame(maxWidth: 680)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.appBackground)
                } else {
                    KeyGate(
                        enrollment: services.keyEnrollment,
                        userId: uid,
                        wallet: services.wallet,
                        eoaTransport: services.eoaWrapTransport,
                        onUnlock: { await session.keyDidUnlock() },
                        onSignOut: { try? services.auth.signOut() }
                    ) {
                        ConsentGate(store: services.consentStore, service: services.consentService) {
                            PaywallGate(
                                subscriptions: services.subscriptions,
                                onSignOut: { try? services.auth.signOut() }
                            ) {
                                MacRootView()
                                    .id(uid)
                                    .modifier(VaultMigrationHost(
                                        model: services.vaultMigration, uid: uid,
                                        resolver: services.vaultRouter?.resolver,
                                        signOut: { try? services.auth.signOut() }
                                    ))
                                    .task(id: uid) {
                                        await services.migrateServerIndexIfNeeded()
                                    }
                            }
                        }
                        .task(id: uid) {
                            await services.entryProcessor.resumePendingJobs()
                            if await services.allowsLegacyScan() { await services.entryProcessor.sweepStuckEntries() }
                        }
                    }
                    .id(uid)
                    .task(id: uid) {
                        guard await services.allowsLegacyScan() else { return }
                        await services.transcriptBackfiller.backfill()
                        await services.entryAIGenerator.sweep()
                        await services.entryAIGenerator.sweepMaps()
                    }
                    .task(id: uid) {
                        await services.dailyGoalReconciler.run()
                    }
                    .task(id: uid) {
                        await checkZKMigration(uid: uid)
                    }
                    .sheet(item: $migrationPresentation) { presentation in
                        if let migrator = services.keyMigrator {
                            ZKMigrationView(
                                userId: presentation.userId,
                                dek: presentation.dek,
                                migrator: migrator,
                                onDone: { migrationPresentation = nil }
                            )
                            .frame(minWidth: 520, minHeight: 460)
                        }
                    }
                }
            }
        }
        .frame(minWidth: 860, minHeight: 600)
        .onAppear {
            appDelegate.onBackgroundURLSessionEvents = { [services] handler in
                services.uploadTransport?.backgroundCompletionHandler = handler
            }
        }
        .environmentObject(services)
        .environmentObject(session)
        .tint(.accentWarm)
        .appearanceRoot()
        .onOpenURL { url in
            _ = GIDSignIn.sharedInstance.handle(url)
        }
        .onChange(of: session.state) { previous, _ in
            if case .signedIn(let uid) = previous { services.releaseLifeStoryReader(owner: uid) }
        }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .active:
                foregroundStart = Date()
                if case .signedIn = session.state {
                    Task { await services.entryProcessor.resumePendingJobs() }
                }
                Analytics.capture(.appOpened)
            case .background:
                guard let start = foregroundStart else { return }
                foregroundStart = nil
                let minutes = max(1, Int(Date().timeIntervalSince(start) / 60))
                Task { try? await services.profiles.recordTimeSpent(minutes: minutes) }
            default:
                break
            }
        }
    }

    @MainActor
    private func checkZKMigration(uid: String) async {
        guard DevFlags.zkMigration else { return }
        guard let dek = services.keys.currentDataKey else { return }
        guard let transport = services.keyMigrationTransport else { return }

        let hasServerWraps: Bool
        do {
            hasServerWraps = try await transport.fetchWraps() != nil
        } catch {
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

private struct ZKMigrationPresentation: Identifiable {
    var id: String { userId }
    let userId: String
    let dek: SymmetricKey
}

/// Shared launch splash matching iOS `SplashView`.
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
