import Foundation
import Combine
import FirebaseAuth
import FirebaseFirestore
import ReownAppKit
import UIKit

/// Dependency container holding one implementation per service protocol.
/// Built once at launch and injected into the SwiftUI environment.
@MainActor
final class AppServices: ObservableObject {

    // The authenticated session owns the reader so finishing a call and leaving
    // the screen cannot tear down its transcript observer mid-generation.
    private var activeLifeStoryReader: (owner: String?, reader: LifeStoryViewModel)?

    func lifeStoryReader() -> LifeStoryViewModel {
        let owner = auth.currentUserId
        if let activeLifeStoryReader, activeLifeStoryReader.owner == owner { return activeLifeStoryReader.reader }
        let reader = LifeStoryViewModel(services: self)
        activeLifeStoryReader = (owner, reader)
        return reader
    }

    func releaseLifeStoryReader(owner: String) {
        if activeLifeStoryReader?.owner == owner { activeLifeStoryReader = nil }
    }

    let auth: AuthService
    let keys: UserKeyStore
    let graphDatabase = GraphDatabaseLifecycle()
    let graphPublication: GraphPublicationAuthority
    /// The route becomes available only once an account-scoped graph reader
    /// has completed its safe initialization.
    @Published var knowledgeGraphRepository: (any KnowledgeGraphRepository)?
    private lazy var graphSession = GraphSessionLifecycle(
        isEnabled: { KnowledgeGraphReleaseGate.enabled },
        currentScope: { [weak self] in self?.currentKnowledgeGraphScope() },
        makeResource: { [weak self] scope in
            guard let self else { throw KnowledgeGraphAvailabilityError.locked }
            let firestore = Firestore.firestore()
            let owners = GraphOwnerRepository(auth: self.auth, keys: self.keys, db: firestore)
            let evidence = try GraphAssertionEvidenceResolver(auth: self.auth, keys: self.keys,
                                                                accountID: scope.accountID, firestore: firestore)
            let repository = try ScopedKnowledgeGraphRepository(
                ownerRepository: owners,
                resolver: evidence,
                firestore: firestore,
                loadUserFacts: { [weak self] in
                    guard let self, self.currentKnowledgeGraphScope() == scope else { return [] }
                    return (try? await self.userFacts.all()) ?? []
                }
            )
            let databaseInstallTask = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled, self.currentKnowledgeGraphScope() == scope else { return }
                do {
                    let database = try GraphDatabase(
                        accountID: scope.accountID,
                        keys: self.keys,
                        currentAccountID: { [weak self] in self?.auth.currentUserId }
                    )
                    guard !Task.isCancelled, self.currentKnowledgeGraphScope() == scope else {
                        database.close()
                        return
                    }
                    try await self.graphDatabase.install(database)
                    if Task.isCancelled || self.currentKnowledgeGraphScope() != scope {
                        self.graphDatabase.close()
                    }
                } catch {
                    if self.currentKnowledgeGraphScope() != scope {
                        self.graphDatabase.close()
                    }
                }
            }
            return GraphSessionResource(repository: repository, stop: { [weak self] in
                databaseInstallTask.cancel()
                repository.stop()
                self?.graphDatabase.close()
            })
        },
        onChange: { [weak self] repository in self?.knowledgeGraphRepository = repository }
    )

    private func currentKnowledgeGraphScope() -> KnowledgeGraphScope? {
        guard UIApplication.shared.isProtectedDataAvailable, let account = auth.currentUserId,
              keys.ownerID == account, keys.currentDataKey != nil else { return nil }
        return KnowledgeGraphScope(accountID: account, keyGeneration: keys.generation)
    }

    /// Called only by the signed-in root after KeyGate has opened.
    func startKnowledgeGraphIfAllowed(accountID: String) {
        graphSession.startIfAllowed(accountID: accountID)
    }

    /// Auth transitions revoke graph state independently of profile enrollment.
    func graphAccountChanged(_ accountID: String?) {
        graphSession.accountChanged(accountID)
        graphPublication.accountChanged(accountID)
        graphDatabase.accountChanged(accountID)
    }
    let journals: JournalRepository
    let profiles: ProfileRepository
    let dailyReports: DailyReportRepository
    let encouragements: EncouragementRepository
    let failedReports: FailedReportStore
    let chats: ChatRepository
    let ai: AIService
    let media: MediaUploader
    let subscriptions: SubscriptionService
    let credits: CreditService
    let speech: SpeechTranscriber
    let ocr: OCRService
    let localModels: LocalModelManager
    let localConversations: LocalConversationService
    let localChatSync: LocalChatSyncStatus
    let voice: VoiceCallService
    let leaderboard: LeaderboardService
    let soul: SoulService
    /// Local record of AI-data-sharing consent (App Store 5.1.1/5.1.2) + the
    /// service that mirrors it to `PUT /v1/consent`. Always non-nil (`mocks()`
    /// wires a no-op transport since there's no live `ProxyAPIClient` there.
    let consentStore: ConsentStore
    let consentService: ConsentService
    /// Proxy client, exposed so views (e.g. the voice-call detail screen) can
    /// reach authed endpoints directly. Optional: mock wiring omits it.
    let api: ProxyAPIClient?
    /// Runs the post-save upload/transcribe pipeline in the background so the
    /// Create screen can dismiss immediately.
    let entryProcessor: EntryProcessor
    /// Shared "safe to interrupt the user" state (milestone gating).
    let activity = AppActivityMonitor()
    /// Durable local store of in-progress drafts (recovered on Home). Injected so
    /// the Create flow, Home, the `EntryProcessor`, and the `EntryFinalizer` all
    /// share ONE instance (retry-rebuild reads what Save retained).
    let drafts: DraftStore
    /// Durable record of in-flight uploads. Held so the recovery screen can tell
    /// a recording that is mid-upload from one that is stuck.
    let uploads: UploadJournal
    /// Live background-upload transport, exposed so the app can forward the
    /// system's background-URLSession completion handler to it (Task 6). Nil for
    /// `mocks()` (the mock transport isn't a `BackgroundUploadTransport`).
    let uploadTransport: BackgroundUploadTransport?
    /// One-time zero-knowledge key-migration helper (phase 1d, gated by
    /// `DevFlags.zkMigration`, OFF by default, deleted after the cutover).
    /// Built from `api` + the iCloud-Keychain-backed `SyncedKeychainStore`;
    /// nil when `api` is nil (`mocks()` never runs the migration path).
    let keyMigrator: ClientKeyEnroller?
    /// Narrow transport used to detect whether the signed-in user already has
    /// server-side wraps (i.e. migration already ran), independent of running
    /// the migration itself. Nil alongside `keyMigrator`.
    let keyMigrationTransport: KeyMigrationTransport?
    /// Resolves the per-user DEK at sign-in, enrolling a brand-new account that
    /// has no key at all, or asking for the recovery code when this device can't
    /// unlock. `KeyGate` renders its state; `SessionStore` waits on it before any
    /// encrypted read/write. See ADR-0114.
    let keyEnrollment: KeyEnrollmentService
    /// The ONE wallet-connect session shared by every wallet feature: SIWE
    /// sign-in/link (inside `auth`) and the eoa key-wrap paths below. Exposed
    /// so `KeyGate`/`SettingsView` reuse the same session rather than opening a
    /// second, independent connection. Nil for `mocks()`.
    let wallet: WalletConnectService?
    /// Reads/writes ONLY the `eoa` wrap slot, leaving icloud+recovery alone.
    /// Nil alongside `api`.
    let eoaWrapTransport: EOAWrapTransport?
    /// Binds the installed DEK to a wallet-signature-derived KEK (the Settings
    /// "Unlock with Wallet" enrollment). Nil alongside `wallet`/`api`.
    let eoaKeyEnroller: EOAKeyEnroller?
    /// App-level observer that reconciles today's daily-goal progress + streak
    /// from the entries created today (self-healing across transcript retries,
    /// edits, and deletes). Started per signed-in user from `LuminaLogApp`.
    let dailyGoalReconciler: DailyGoalReconciler
    /// "Memory": encrypted facts extracted from the journal (ADR-0164).
    let userFacts: UserFactRepository
    /// Keeps `userFacts` caught up (foreground, background refresh, the facts screen).
    /// Nil when the AI service cannot extract (mock wiring).
    let userFactReconciler: UserFactReconciler?
    let personaMemoryService: PersonaMemoryService?
    /// Re-transcribes voice/video entries whose transcript failed or came back
    /// degenerate, from the durable S3 audio, and refreshes their derived AI.
    /// Run once per signed-in user at launch from `LuminaLogApp`.
    let transcriptBackfiller: TranscriptBackfiller
    /// Headless entry-AI generation (summary/insights/prompts). The launch sweep
    /// (`sweep()`) and the same instance the finalize pipeline uses to generate at
    /// save. Shared so both paths dedup against one another.
    let entryAIGenerator: EntryAIGenerator
    /// Encrypts + re-uploads webhook-staged voice recordings on next foreground.
    /// Nil when `api` is nil (`mocks()`), like other network-backed helpers.
    let voiceRecordingImporter: VoiceRecordingImporter?

    // MARK: - Agent Info Requests

    let inboxService: InboxService
    /// Persona catalogue and favorites. Mock-backed when there is no live API client.
    lazy var personaService: PersonaService = api.map { ProxyPersonaService(api: $0, auth: auth) } ?? MockPersonaService()
    /// Drafts answers from on-device journal context. Nil in `mocks()` builds
    /// that don't wire one, which hides the "Draft with AI" button.
    let infoAnswerDrafter: InfoAnswerDrafting?

    init(
        auth: AuthService,
        keys: UserKeyStore,
        journals: JournalRepository,
        profiles: ProfileRepository,
        dailyReports: DailyReportRepository,
        encouragements: EncouragementRepository,
        failedReports: FailedReportStore,
        chats: ChatRepository,
        ai: AIService,
        media: MediaUploader,
        subscriptions: SubscriptionService,
        credits: CreditService,
        speech: SpeechTranscriber,
        ocr: OCRService,
        voice: VoiceCallService,
        leaderboard: LeaderboardService,
        soul: SoulService,
        consentStore: ConsentStore,
        consentService: ConsentService,
        entryProcessor: EntryProcessor,
        drafts: DraftStore,
        uploads: UploadJournal,
        api: ProxyAPIClient? = nil,
        uploadTransport: BackgroundUploadTransport? = nil,
        keyMigrator: ClientKeyEnroller? = nil,
        keyMigrationTransport: KeyMigrationTransport? = nil,
        keyEnrollment: KeyEnrollmentService,
        entryAIGenerator: EntryAIGenerator,
        wallet: WalletConnectService? = nil,
        eoaWrapTransport: EOAWrapTransport? = nil,
        eoaKeyEnroller: EOAKeyEnroller? = nil,
        inboxService: InboxService,
        infoAnswerDrafter: InfoAnswerDrafting? = nil,
        userFacts: UserFactRepository? = nil,
        localChatSync: LocalChatSyncStatus? = nil
    ) {
        self.auth = auth
        self.keys = keys
        self.graphPublication = GraphPublicationAuthority {
            guard let account = auth.currentUserId, keys.ownerID == account,
                  keys.currentDataKey != nil, UIApplication.shared.isProtectedDataAvailable else { return nil }
            return GraphPublicationIdentity(accountID: account, keyGeneration: keys.generation)
        }
        self.journals = journals
        self.profiles = profiles
        self.dailyReports = dailyReports
        self.encouragements = encouragements
        self.failedReports = failedReports
        self.chats = chats
        self.ai = ai
        self.media = media
        self.subscriptions = subscriptions
        self.credits = credits
        self.speech = speech
        self.ocr = ocr
        let assets = LocalModelAssetStore.live()
        let engine = LocalModelEngine(assets: assets, backend: MLXLocalModelBackend())
        let models = LocalModelManager(assets: assets, generator: engine)
        localModels = models
        let resolvedUserFacts = userFacts ?? InMemoryUserFactRepository()
        localConversations = LocalConversationService(
            manager: models, chats: chats, journals: journals,
            cachedProfile: { uid in try await profiles.cachedProfile(accountID: uid) },
            cachedFacts: { uid in
                guard DevFlags.userFacts else { return [] }
                return try await resolvedUserFacts.cached(accountID: uid)
            },
            cachedMirror: { uid, id in try await encouragements.cachedMirrorFocalText(accountID: uid, id: id) },
            currentAccountID: { auth.currentUserId }
        )
        self.localChatSync = localChatSync ?? LocalChatSyncStatus()
        self.voice = voice
        self.leaderboard = leaderboard
        self.soul = soul
        self.consentStore = consentStore
        self.consentService = consentService
        self.entryProcessor = entryProcessor
        self.drafts = drafts
        self.uploads = uploads
        self.api = api
        self.uploadTransport = uploadTransport
        self.keyMigrator = keyMigrator
        self.keyMigrationTransport = keyMigrationTransport
        self.keyEnrollment = keyEnrollment
        self.entryAIGenerator = entryAIGenerator
        self.wallet = wallet
        self.eoaWrapTransport = eoaWrapTransport
        self.eoaKeyEnroller = eoaKeyEnroller
        self.inboxService = inboxService
        self.infoAnswerDrafter = infoAnswerDrafter
        self.dailyGoalReconciler = DailyGoalReconciler(journals: journals, profiles: profiles, chats: chats)
        (ai as? ProxyAIService)?.mirrorFocalProvider = { [encouragements] id in
            guard let message = try? await encouragements.message(id: id) else { return nil }
            let inputs = try? await encouragements.inputs(forDateKey: EncouragementIds.dateKeyPrefix(id))
            return MirrorChatContext.focalText(message: message, inputs: inputs ?? nil)
        }
        // Built here (not in the factories) from the injected repositories, mirroring
        // `dailyGoalReconciler`. The recoverer is the same fetch→decrypt→transcribe
        // path the manual Retry uses; `recover`'s `save` handles re-embedding/goal.
        let transcriptRecoverer = TranscriptRecoverer(
            journals: journals, profiles: profiles, ai: ai, media: media)
        self.transcriptBackfiller = TranscriptBackfiller(
            journals: journals, ai: ai, recover: { await transcriptRecoverer.recover($0) })
        self.voiceRecordingImporter = api.map {
            VoiceRecordingImporter(api: $0, media: media, keys: keys, repository: chats)
        }
        self.userFacts = resolvedUserFacts
        let resolvedPersonaMemory: PersonaMemoryService?
        if let extractor = ai as? UserFactExtracting {
            resolvedPersonaMemory = PersonaMemoryService(
                store: PersonaMemoryRepository(auth: auth, keys: keys), extractor: extractor,
                auth: auth, keys: keys, consent: { [consentStore] in consentStore.hasConsentedAI })
        } else {
            resolvedPersonaMemory = nil
        }
        self.personaMemoryService = resolvedPersonaMemory
        if let router = chats as? PersonaChatRepository, let personaMemories = resolvedPersonaMemory {
            router.beforePersonaDelete = { chat in try await personaMemories.removeSource(chat: chat) }
        }
        if let extractor = ai as? UserFactExtracting {
            let reconciler = UserFactReconciler(
                extractor: extractor,
                extractGraphCandidate: { [auth, keys, consentStore] episode, onAttempt, validate in
                    guard DevFlags.graphCandidateExtraction, episode.date >= DevFlags.graphCandidateStartDate else { return false }
                    guard let uid = auth.currentUserId, keys.ownerID == uid, keys.currentCipher != nil else {
                        throw GraphCandidateError.staleSession
                    }
                    let generation = keys.generation
                    let check: GraphCandidateExtraction.Validate = {
                        try validate()
                        guard DevFlags.graphCandidateExtraction, consentStore.hasConsentedAI,
                              auth.currentUserId == uid, keys.ownerID == uid,
                              keys.generation == generation, keys.currentCipher != nil else {
                            throw GraphCandidateError.staleSession
                        }
                    }
                    let reader = try GraphEvidenceReader(auth: auth, keys: keys, accountID: uid)
                    let store = GraphCandidateRepository(auth: auth, keys: keys)
                    let worker = GraphCandidateExtraction(extractor: extractor,
                        read: { try await reader.readCurrent(sourceID: $0) },
                        load: { source, check in try await store.load(source: source, validateSource: check) },
                        save: { record, source, check in try await store.save(record, source: source, validateSource: check) })
                    return try await worker.extract(episode: episode, onAttempt: onAttempt, validate: check)
                },
                repository: resolvedUserFacts,
                loadEntries: { [journals] in try await journals.fetchAllEntriesWithSource() },
                loadChats: { [chats] in
                    let (allChats, isFromServer) = try await chats.fetchAllChatsWithSource()
                    var pairs: [(Chat, [ChatMessage])] = []
                    pairs.reserveCapacity(allChats.count)
                    for chat in allChats {
                        guard chat.localModelID == nil else {
                            pairs.append((chat, []))
                            continue
                        }
                        let msgs = (try? await chats.fetchMessages(chatId: chat.id)) ?? []
                        pairs.append((chat, msgs))
                    }
                    return (pairs, isFromServer)
                },
                hasConsent: { [consentStore] in consentStore.hasConsentedAI }
            )
            self.userFactReconciler = reconciler
            entryAIGenerator.onEntryFinalized = { [weak reconciler] entry in
                guard let episode = UserFactPlanner.episode(from: entry, requireSettled: false) else { return }
                Task { await reconciler?.extractNow(episode: episode) }
            }
            entryAIGenerator.onMapGenerated = { [weak reconciler] entry in
                Task { await reconciler?.linkBeats(for: entry) }
            }
        } else {
            self.userFactReconciler = nil
        }
        self.localConversations.graphContext = { [weak self] query, now in
            guard DevFlags.graphConversationContext, let repo = self?.knowledgeGraphRepository else { return nil }
            return await repo.conversationContext(for: query, asOf: now, maxCharacters: 1_600)
        }
        // Voice & chat memory: prefer bounded local knowledge-graph context when enabled,
        // falling back to current facts from "Memory" (ADR-0164).
        if let proxy = ai as? ProxyAIService {
            proxy.conversationAccountGuard = { [localConversations] uid in try localConversations.accountGuard(for: uid) }
            proxy.aiConsentGuard = { [consentStore] in consentStore.hasConsentedAI }
            let facts = resolvedUserFacts
            let personaMemories = self.personaMemoryService
            proxy.personaMemoryContextProvider = { uid, personaID, query in
                try await personaMemories?.context(accountID: uid, personaID: personaID, query: query)
            }
            proxy.memoryContextProvider = { [weak self, facts] query, now in
                let graphText: String?
                if DevFlags.graphConversationContext, let repo = self?.knowledgeGraphRepository {
                    graphText = await repo.conversationContext(for: query, asOf: now, maxCharacters: 1_600)
                } else {
                    graphText = nil
                }
                let legacyText: String?
                if DevFlags.userFacts {
                    let current = (try? await facts.all()) ?? []
                    if let query {
                        legacyText = UserFactsMemory.conversationBlock(facts: current, query: query, now: now)
                    } else {
                        legacyText = UserFactsMemory.openingBlock(facts: current, limit: 3)
                    }
                } else {
                    legacyText = nil
                }
                if let graphText, !graphText.isEmpty {
                    guard let legacyText, !legacyText.isEmpty else { return graphText }
                    let combined = "\(graphText)\n\n\(legacyText)"
                    let limit = 2_400
                    return combined.count <= limit ? combined : String(combined.prefix(limit))
                }
                return legacyText
            }
        }
    }

    /// Production service wiring: always uses Firebase and real backends.
    static func live() -> AppServices {
        let api = ProxyAPIClient(
            baseURL: AppConfig.proxyBaseURL,
            tokenProvider: FirebaseTokenProvider(),
            modelSettings: AIModelSettingsStore(currentUserID: { Auth.auth().currentUser?.uid })
        )
        // Reown (WalletConnect) must be configured exactly once, before any
        // `LiveWalletConnectService` instance touches `AppKit.instance` (a
        // lazy static that `fatalError`s if `.configure` was never called).
        // `configure` no-ops when `projectId` is empty (Local.xcconfig not
        // set), so wallet-connect stays inert rather than crashing the app.
        LiveWalletConnectService.configure(
            projectId: AppConfig.reownProjectId ?? "",
            metadata: AppMetadata(
                name: "Argo",
                description: "Argo: a private, end-to-end encrypted AI journal.",
                url: "https://myargoquest.com",
                icons: ["https://myargoquest.com/logo-icon.png"],
                // `Redirect.init` only throws for an invalid/missing universal
                // link under `linkMode: true`; this call passes neither
                // (`linkMode` defaults to false, `universal` is nil), so it
                // cannot fail.
                redirect: try! AppMetadata.Redirect(
                    native: "com.konradgnat.luminalog://", universal: nil)
            )
        )
        // ONE wallet-connect session for the whole app: SIWE sign-in/link and
        // the eoa key-wrap enrollment/unlock all drive this same instance, so a
        // wallet connected for one is already connected for the other.
        let wallet = LiveWalletConnectService()
        let auth = FirebaseAuthService(
            walletFlow: WalletSignInFlow(
                wallet: wallet,
                authClient: LiveSIWEAuthClient(baseURL: AppConfig.proxyBaseURL, authenticatedClient: api)
            )
        )
        // Zero-knowledge key path: the DEK is loaded ON DEVICE from KEK_icloud (iCloud
        // Keychain) + the server's opaque client wraps (which the server cannot open).
        // There is NO server fallback. The legacy /bootstrap path (which handed the
        // server a DEK) was deleted at the cutover, so the server holds no key, ever.
        // AI-data-sharing consent (App Store 5.1.1/5.1.2): local record + the
        // service that mirrors it to the server so `requireAiConsent` passes.
        let consentStore = ConsentStore()
        let consentService = ConsentService(api: api, store: consentStore)
        // Client-side backstop (Task 7): if an AI call races ahead of the
        // consent sync and the server 403s for a missing consent record,
        // re-sync consent once and retry the request. Weak capture avoids a
        // retain cycle (`consentService.api` already holds `api`).
        api.consentRecovery = { [weak consentService] in try await consentService?.sync() }

        let migrationTransport = ProxyKeyMigrationTransport(api: api)
        let keys = UserKeyStore(
            provider: ICloudKeyProvider(iCloudStore: SyncedKeychainStore(), transport: migrationTransport),
            secrets: KeychainStore()
        )

        let subscriptions: SubscriptionService
        let credits: CreditService
        if let key = AppConfig.revenueCatAPIKey {
            subscriptions = RevenueCatSubscriptionService(
                apiKey: key,
                appUserId: auth.currentUserId
            )
            credits = RevenueCatCreditService(auth: auth)
        } else {
            subscriptions = MockSubscriptionService()
            credits = MockCreditService()
        }

        let baseJournals = FirestoreJournalRepository(auth: auth, keys: keys)
        let profiles = FirestoreProfileRepository(auth: auth, keys: keys)
        let dailyReports = FirestoreDailyReportRepository(auth: auth, keys: keys)
        let encouragements = FirestoreEncouragementRepository(auth: auth, keys: keys)
        let failedReports = FailedReportStore(auth: auth)
        let media = ProxyMediaUploader(api: api, keys: keys, auth: auth)
        let syncStatus = LocalChatSyncStatus()
        let baseChats = FirestoreChatRepository(auth: auth, keys: keys, media: media, syncStatus: syncStatus)

        // Semantic RAG runs entirely SERVER-side (zero-knowledge): the client chunks
        // on-device (`JournalChunker`) and ships plaintext chunks to `/v1/rag/*`, where
        // the server's active provider embeds them (BGE-M3, via Venice or Morpheus);
        // only vectors + metadata persist server-side. No embedding model is ever
        // downloaded to the device.
        let coordinator: SemanticIndexCoordinating = ServerSemanticIndex(rag: RagService(api: api))
        // Lifecycle hooks: create/edit -> index, delete -> remove (gated on
        // `DevFlags.aiModel1`, fire-and-forget).
        let journals = IndexingJournalRepository(base: baseJournals, coordinator: coordinator)
        // Persona conversations live in their own `personaChats_dev` collection and skip
        // the indexer. Everything else goes to the same repositories as before.
        let chats = PersonaChatRepository(
            standard: IndexingChatRepository(base: baseChats, coordinator: coordinator),
            persona: FirestoreChatRepository(auth: auth, keys: keys, media: media, syncStatus: syncStatus,
                                             collectionName: FirestoreChatRepository.personaCollectionName)
        )

        // Model-1 (zero-knowledge) collaborators are injected so, when
        // `DevFlags.aiModel1` is ON, the AI service can gather PLAINTEXT context
        // (decrypted entries, bio/profile, chat history) on device and rank it with
        // the on-device semantic index. With the flag OFF (production) these are
        // unused and behavior is unchanged.
        let ai = ProxyAIService(
            api: api, journals: journals, profiles: profiles, chats: chats,
            dailyReports: dailyReports, coordinator: coordinator
        )
        let ocr = VisionOCRService()

        // Durable upload journal + background-session UploadManager (Tasks 3–5).
        // The AppDelegate/background-events + relaunch-resume hookup is Task 6.
        let uploadJournal = UploadJournal(directory: UploadJournal.defaultDirectory())
        // Auto-recovers a failed/empty voice transcript from the uploaded S3 audio
        // (the same fetch→decrypt→transcribe path the manual Retry button uses).
        let transcriptRecoverer = TranscriptRecoverer(
            journals: journals, profiles: profiles, ai: ai, media: media)
        // ONE shared draft store across Create/Home/processor/finalizer (retry
        // rebuild reads what Save retained).
        let drafts = DraftStore()
        // Headless entry-AI generation shared by the finalize pipeline (generate at
        // save) and the launch sweep. `UIKitBackgroundActivity` keeps a brief
        // backgrounding from aborting an in-flight generation.
        let entryAIGenerator = EntryAIGenerator(
            journals: journals, ai: ai, backgroundActivity: UIKitBackgroundActivity())
        let finalizer = EntryFinalizer(
            journals: journals, profiles: profiles, ai: ai,
            recoverer: transcriptRecoverer, drafts: drafts, aiGenerator: entryAIGenerator)
        let transport = BackgroundUploadTransport()
        // Instantiate the background session at launch so it can receive delegate
        // events (incl. the relaunch-delivered completion handler) right away.
        transport.activate()
        let uploadManager = UploadManager(
            journal: uploadJournal,
            transport: transport,
            presign: { [weak media] upload in
                guard let owner = uploadJournal.entry(draftId: upload.journalId)?.userId,
                      auth.currentUserId == owner else { throw LocalConversationError.unavailable }
                guard let media else { throw MediaUploaderError.noUploadURL }
                let ext = (upload.encryptedPath as NSString).pathExtension
                // Passing the staged `s3Key` re-presigns the SAME object: the server
                // ignores `ext`/`bytes` when an `s3Key` is supplied (it reuses the key
                // verbatim), so the placeholder `"bin"`/`0` here are inert: key
                // stability across re-presigns depends on that server behavior.
                let (_, url) = try await media.presignUpload(
                    s3Key: upload.s3Key, kind: upload.kind, ext: ext.isEmpty ? "bin" : ext,
                    bytes: 0, journalId: upload.journalId)
                return url
            },
            onFinalize: { pending in
                guard auth.currentUserId == pending.userId else { return false }
                return await finalizer.finalize(pending)
            },
            // When an upload permanently fails (attempt cap hit), flip the entry to
            // `.failed` so it stops lying "Uploading…" and surfaces the Retry button.
            // The durable journal record is retained by UploadManager on this path,
            // so we can rebuild the entry shape from it.
            onPermanentFailure: { [uploadJournal] draftId in
                guard let pending = uploadJournal.entry(draftId: draftId) else { return }
                await finalizer.markFailed(pending)
            }
        )

        // One-time ZK migration collaborators (phase 1d). Reuses `migrationTransport`
        // built above for the read path. Actually running/prompting stays gated behind
        // `DevFlags.zkMigration` (OFF by default) in `LuminaLogApp`.
        let keyMigrator = ClientKeyEnroller(transport: migrationTransport, iCloudStore: SyncedKeychainStore())

        // First-run key enrollment + recovery-code unlock. Shares the enroller and
        // transport above: a brand-new account has neither an iCloud KEK nor server
        // wraps, so without this it could never obtain a DEK and every entry it
        // saved would fail closed, silently (ADR-0114).
        let keyEnrollment = KeyEnrollmentService(
            keys: keys, enroller: keyMigrator, transport: migrationTransport
        )

        // Additive third wrap slot: a DEK copy wrapped under a KEK derived from
        // the wallet's signature over a fixed message. Purely opt-in, and it
        // never touches the icloud/recovery pair above.
        let eoaWrapTransport = ProxyEOAWrapTransport(api: api)
        let eoaKeyEnroller = EOAKeyEnroller(
            wallet: wallet, eoaCheck: RPCEOACheck(), transport: eoaWrapTransport
        )

        // The Soul Constellation is now computed SERVER-side (from the indexed chunk
        // vectors, on `/v1/rag/index`); the Soul UI reads it via `GET /v1/soul`. No
        // on-device rebuild/sync remains.

        let localSpeech = ArgoSpeechFeatureTranscriber(auth: auth)
        TranscriptRecoverer.sharedSpeech = localSpeech
        return AppServices(
            auth: auth,
            keys: keys,
            journals: journals,
            profiles: profiles,
            dailyReports: dailyReports,
            encouragements: encouragements,
            failedReports: failedReports,
            chats: chats,
            ai: ai,
            media: media,
            subscriptions: subscriptions,
            credits: credits,
            speech: localSpeech,
            ocr: ocr,
            voice: LocalVoiceCallService(api: api, ai: ai, media: media, chats: chats),
            leaderboard: ProxyLeaderboardService(api: api),
            soul: ProxySoulService(api: api),
            consentStore: consentStore,
            consentService: consentService,
            entryProcessor: BackgroundEntryProcessor(
                dependencies: BackgroundEntryProcessor.Dependencies(
                    journals: journals, profiles: profiles, ai: ai,
                    speech: localSpeech, auth: auth, media: media, ocr: ocr,
                    transcoder: VideoTranscoder(), journal: uploadJournal,
                    uploadManager: uploadManager, finalizer: finalizer, drafts: drafts, api: api
                ),
                connectivity: ConnectivityMonitor.shared
            ),
            drafts: drafts,
            uploads: uploadJournal,
            api: api,
            uploadTransport: transport,
            keyMigrator: keyMigrator,
            keyMigrationTransport: migrationTransport,
            keyEnrollment: keyEnrollment,
            entryAIGenerator: entryAIGenerator,
            wallet: wallet,
            eoaWrapTransport: eoaWrapTransport,
            eoaKeyEnroller: eoaKeyEnroller,
            inboxService: ProxyInboxService(api: api),
            infoAnswerDrafter: InfoAnswerDrafter(
                api: api, journals: journals, profiles: profiles, searcher: coordinator
            ),
            userFacts: FirestoreUserFactRepository(auth: auth, keys: keys),
            localChatSync: syncStatus
        )
    }

    /// One-time server-RAG migration: ship the existing local corpus to the server
    /// index (a no-op after it succeeds once / for a fresh install). Fired once per
    /// signed-in user from `LuminaLogApp`. New entries index themselves via
    /// `IndexingJournalRepository` on save/edit. See `ProxyAIService.warmSemanticIndex`.
    func migrateServerIndexIfNeeded() async {
        await ai.warmSemanticIndex()
    }

    /// All-mock wiring: previews and unit tests only.
    static func mocks(signedIn: Bool = false) -> AppServices {
        let auth = MockAuthService(signedIn: signedIn)
        let chats = MockChatRepository()
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: KeychainStore())
        let journals = MockJournalRepository()
        let profiles = MockProfileRepository()
        let dailyReports = MockDailyReportRepository()
        let encouragements = InMemoryEncouragementRepository()
        let failedReports = FailedReportStore(auth: auth, directory: FileManager.default.temporaryDirectory)
        let ai = MockAIService()
        let media = MockMediaUploader()
        let ocr = VisionOCRService()

        // No live `ProxyAPIClient` in mock wiring, so mirror consent through a
        // no-op transport so `ConsentGate`/`ConsentService` are always usable.
        let consentStore = ConsentStore()
        let consentService = ConsentService(api: NoOpConsentAPI(), store: consentStore)

        // Mock upload pipeline: a transport that always "succeeds" so previews
        // never hit the network. Real wiring lives in `live()`.
        let uploadJournal = UploadJournal(
            directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("MockUploads", isDirectory: true))
        let drafts = DraftStore()
        let entryAIGenerator = EntryAIGenerator(journals: journals, ai: ai)
        let finalizer = EntryFinalizer(
            journals: journals, profiles: profiles, ai: ai, drafts: drafts,
            aiGenerator: entryAIGenerator)
        let uploadManager = UploadManager(
            journal: uploadJournal,
            transport: AlwaysOKTransport(),
            presign: { _ in URL(fileURLWithPath: "/dev/null") },
            onFinalize: { pending in await finalizer.finalize(pending) }
        )

        return AppServices(
            auth: auth,
            keys: keys,
            journals: journals,
            profiles: profiles,
            dailyReports: dailyReports,
            encouragements: encouragements,
            failedReports: failedReports,
            chats: chats,
            ai: ai,
            media: media,
            subscriptions: MockSubscriptionService(),
            credits: MockCreditService(),
            // Speech + OCR run fully on-device; real implementations work in
            // previews too. MockSpeechTranscriber/MockOCRService are for unit
            // tests only (deterministic scripted output).
            speech: AppleSpeechTranscriber(),
            ocr: ocr,
            voice: MockVoiceCallService(chats: chats),
            leaderboard: MockLeaderboardService(),
            soul: MockSoulService(),
            consentStore: consentStore,
            consentService: consentService,
            entryProcessor: BackgroundEntryProcessor(
                dependencies: BackgroundEntryProcessor.Dependencies(
                    journals: journals, profiles: profiles, ai: ai, media: media, ocr: ocr,
                    transcoder: VideoTranscoder(), journal: uploadJournal,
                    uploadManager: uploadManager, finalizer: finalizer, drafts: drafts
                )
            ),
            drafts: drafts,
            uploads: uploadJournal,
            keyEnrollment: KeyEnrollmentService(
                keys: keys,
                enroller: ClientKeyEnroller(
                    transport: MockKeyMigrationTransport(), iCloudStore: KeychainStore()
                ),
                transport: MockKeyMigrationTransport()
            ),
            entryAIGenerator: entryAIGenerator,
            inboxService: MockInboxService(),
            infoAnswerDrafter: MockInfoAnswerDrafter()
        )
    }
}

/// Demo/preview upload transport that reports success without any network I/O.
private final class AlwaysOKTransport: UploadTransport {
    func put(file: URL, to url: URL) async -> Int { 200 }
}

/// Demo/preview consent transport. `mocks()` has no live `ProxyAPIClient` to
/// PUT through, and previews/tests never exercise this path.
private final class NoOpConsentAPI: ConsentAPIPutting {
    func put(path: String, body: some Encodable) async throws {}
}
