import Foundation
import OSLog

/// Where the app is in the auth lifecycle.
enum SessionState: Equatable {
    case loading
    case signedOut
    case signedIn(userId: String)
}

/// Owns the auth lifecycle: consumes the auth-state stream, routes between
/// signed-out and signed-in, ensures the `users/{uid}` document exists,
/// mirrors the live profile, and keeps the subscription identity in sync.
@MainActor
final class SessionStore: ObservableObject {

    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "session")

    @Published private(set) var state: SessionState = .loading
    @Published private(set) var profile: UserProfile?
    /// True for the duration of the first sign-in session (Firestore document
    /// was just created). Resets to false on sign-out.
    @Published private(set) var isNewUser: Bool = false

    private let auth: AuthService
    private let keys: UserKeyStore
    private let keyEnrollment: KeyEnrollmentService
    private let profiles: ProfileRepository
    private let subscriptions: SubscriptionService
    private let onboarding: OnboardingStore
    private let consentService: ConsentService

    private var conversationAuthTask: Task<Void, Never>?
    private var graphAuthTask: Task<Void, Never>?
    private var authTask: Task<Void, Never>?
    private var profileTask: Task<Void, Never>?
    /// The user whose post-key bootstrap has already run, so a later
    /// `keyDidUnlock()` (recovery-code path) can't repeat it.
    private var bootstrappedUid: String?

    init(
        auth: AuthService,
        keys: UserKeyStore,
        keyEnrollment: KeyEnrollmentService,
        profiles: ProfileRepository,
        subscriptions: SubscriptionService,
        onboarding: OnboardingStore,
        consentService: ConsentService,
        changeConversationAccount: ((String?) async -> Void)? = nil,
        changeGraphAccount: ((String?) -> Void)? = nil
    ) {
        self.auth = auth
        self.keys = keys
        self.keyEnrollment = keyEnrollment
        self.profiles = profiles
        self.subscriptions = subscriptions
        self.onboarding = onboarding
        self.consentService = consentService
        if let changeGraphAccount {
            let changes = auth.authStateStream()
            graphAuthTask = Task {
                for await uid in changes {
                    guard !Task.isCancelled else { return }
                    changeGraphAccount(uid)
                }
            }
        }
        // Profile creation, key enrollment and consent may be waiting for a
        // network response. Audio and inference must stop as soon as auth changes.
        if let changeConversationAccount {
            let changes = auth.authStateStream()
            conversationAuthTask = Task {
                var previous: String?
                var initialized = false
                for await uid in changes {
                    guard !Task.isCancelled else { return }
                    guard !initialized || uid != previous else { continue }
                    previous = uid
                    initialized = true
                    await changeConversationAccount(uid)
                }
            }
        }

        authTask = Task { [weak self] in
            guard let stream = self?.auth.authStateStream() else { return }
            for await uid in stream {
                guard let self, !Task.isCancelled else { return }
                await self.handleAuthChange(uid)
            }
        }
    }

    deinit {
        authTask?.cancel()
        conversationAuthTask?.cancel()
        graphAuthTask?.cancel()
        profileTask?.cancel()
    }

    // MARK: - Auth transitions

    private func handleAuthChange(_ uid: String?) async {
        // Ignore duplicate emissions (e.g. token refreshes re-yield the uid).
        switch (state, uid) {
        case (.signedIn(let current), .some(let next)) where current == next:
            return
        case (.signedOut, nil):
            return
        default:
            break
        }

        // Capture the previously signed-in user so we can clear their key.
        let previousUid: String?
        if case .signedIn(let u) = state { previousUid = u } else { previousUid = nil }

        // Profile streams capture the user at creation — always tear the
        // current one down and re-create it for the new user.
        profileTask?.cancel()
        profileTask = nil

        if let uid {
            bootstrappedUid = nil
            Analytics.identify(uid: uid)
            state = .signedIn(userId: uid)
            // Resolve the encryption key BEFORE any read/write: ensureUserDocument
            // seeds an encrypted profile and the profile stream decrypts. This
            // ENROLLS a brand-new account (which has no key at all) rather than
            // leaving it silently unable to persist anything — see ADR-0114.
            await keyEnrollment.resolve(userId: uid)
            // Enrollment is non-interactive, so a new user is already unlocked
            // here (only the code acknowledgement is still pending). The
            // recovery-code path isn't — `KeyGate` calls `keyDidUnlock()` when
            // the user finishes it.
            await bootstrapSignedInUser()
            await subscriptions.setUser(uid)
            // Best-effort: mirror a locally-consented new user's AI-data-sharing
            // choice (recorded pre-auth in onboarding) to the server before the
            // app makes any AI calls. Never throws; a failure just leaves
            // `needsServerSync` true so a later launch retries.
            await consentService.syncIfNeeded()
        } else {
            if let previousUid {
                keys.signOut(userId: previousUid)
                // The onboarding draft and the buffered Soul consent are PRE-AUTH
                // buffers held in device-wide storage. Left behind at sign-out (a
                // merge that failed stays buffered by design), they would be applied
                // to whoever signs in next — stamping one person's name, biography
                // and public-NFT consent onto a different account. Only a real
                // sign-out clears them: the first `nil` on a cold launch must leave
                // a pre-auth draft alone so onboarding survives an app kill.
                onboarding.clearDraft()
                onboarding.clearPendingSoulConsent()
            }
            keyEnrollment.reset()
            bootstrappedUid = nil
            // Decrypted plaintext must not outlive the session.
            Task.detached { await MediaContentCache().purge() }
            // A shared device must not attribute the next account's events to
            // the previous person.
            Analytics.reset()
            state = .signedOut
            isNewUser = false
            profile = nil
            await subscriptions.setUser(nil)
        }
    }

    /// Everything that needs the DEK: seed `users/{uid}`, merge the buffered
    /// onboarding answers, and start mirroring the live profile. No-ops until a
    /// key is available (the recovery-code path defers it), and runs at most once
    /// per signed-in user.
    private func bootstrapSignedInUser() async {
        guard case .signedIn(let uid) = state else { return }
        guard keys.currentCipher != nil, bootstrappedUid != uid else { return }
        bootstrappedUid = uid

        let createdNewUser = await ensureUserDocument()
        isNewUser = createdNewUser
        await mergeOnboardingDraftIfPresent(overwriteExisting: createdNewUser)
        startProfileStream()
    }

    /// Called by `KeyGate` once the user unlocks with their recovery code, so the
    /// profile seed + stream that were skipped at sign-in run now.
    func keyDidUnlock() async {
        await bootstrapSignedInUser()
    }

    /// Creates `users/{uid}` on first sign-in. Returns `true` if it created the
    /// document. Failure is logged, not fatal: routing into the app must not be
    /// blocked by a transient write error (treated as "not newly created").
    private func ensureUserDocument() async -> Bool {
        let info = auth.currentUserInfo
        do {
            return try await profiles.ensureUserDocument(
                displayName: info?.displayName,
                email: info?.email,
                photoURL: info?.photoURL
            )
        } catch {
            Self.logger.error("ensureUserDocument failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Merges buffered onboarding answers into the profile after the user doc is
    /// ensured, then clears the local draft. For a brand-new account the answers
    /// win over provider-seeded defaults (`overwriteExisting`); for a returning
    /// user only blank fields are filled. Best-effort: failures are logged, never
    /// block routing into the app.
    private func mergeOnboardingDraftIfPresent(overwriteExisting: Bool) async {
        guard case .signedIn(let uid) = state else { return }

        // The buffers are filled in pre-auth, so the first account to sign in owns
        // them. One that another account already claimed — because its merge failed
        // and stayed buffered for a retry — must never be applied here; sign-out is
        // the primary clear, this is the backstop for a direct account switch.
        guard onboarding.draftBelongs(to: uid) else {
            onboarding.clearDraft()
            onboarding.clearPendingSoulConsent()
            return
        }
        onboarding.claimDraft(for: uid)

        // Record the public-Soul NFT consent answered during onboarding (pre-auth), now
        // that we're signed in. The server gates minting on `consent.soulPublicNft`, so
        // the Soul never mints unless the user accepted. Runs independent of the draft.
        if let granted = onboarding.pendingSoulConsent {
            do {
                try await profiles.recordSoulConsent(granted)
                onboarding.clearPendingSoulConsent()
            } catch {
                Self.logger.error("soul consent record failed: \(error.localizedDescription, privacy: .public)")
            }
        }

        let draft = onboarding.loadDraft()
        guard !draft.isEmpty else { return }
        do {
            try await profiles.mergeOnboardingDraft(draft, overwriteExisting: overwriteExisting)
            onboarding.clearDraft()
        } catch {
            Self.logger.error("onboarding merge failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Call after the user completes onboarding while already signed in, so the
    /// draft answers are merged into their Firestore profile immediately.
    func mergeOnboardingDraft() async {
        await mergeOnboardingDraftIfPresent(overwriteExisting: isNewUser)
    }

    private func startProfileStream() {
        profileTask = Task { [weak self] in
            guard let stream = self?.profiles.profile() else { return }
            for await profile in stream {
                guard let self, !Task.isCancelled else { return }
                self.profile = profile
            }
        }
    }
}
