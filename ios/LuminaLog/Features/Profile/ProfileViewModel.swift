import Foundation
import OSLog
import Security

struct AccountDeletionResponse: Decodable { let status: String }
private struct AccountDeletionRequest: Encodable { let deletionProof: String? }
protocol AccountDeletionAPI {
    func startAccountDeletion(accountID: String, deletionProof: String?) async throws -> AccountDeletionResponse
}
extension ProxyAPIClient: AccountDeletionAPI {
    /// One request: the server deletes the sign-in, then the account's data, and answers "completed".
    func startAccountDeletion(accountID: String, deletionProof: String?) async throws -> AccountDeletionResponse {
        try await ProxyAPIClient.$retrievalAccount.withValue(accountID) {
            try await post(path: "/v1/account/deletion", body: AccountDeletionRequest(deletionProof: deletionProof))
        }
    }
}

/// Drives the Profile & Settings screen (design §9): live profile with
/// editable name/bio/avatar, the subscription row, and the sign-out /
/// delete-account flows.
@MainActor
final class ProfileViewModel: ObservableObject {

    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "profile")

    /// Sentinel `journalId` for media that belongs to the profile rather
    /// than a journal entry (avatar uploads share the journal-media path).
    static let avatarJournalId = "profile"

    // MARK: Live state

    @Published private(set) var profile: UserProfile?
    @Published private(set) var entitlement: Entitlement?
    @Published private(set) var creditBalance: Int = 0

    // MARK: Avatar

    /// Resolved display URL for the avatar (s3Key → presigned/local URL).
    @Published private(set) var avatarURL: URL?
    @Published private(set) var isUploadingPhoto = false

    // MARK: Activity & errors

    @Published private(set) var isDeletingAccount = false
    var accountDeletionRequiresPassword: Bool { auth.accountDeletionRequiresPassword }
    @Published var errorMessage: String?

    // MARK: Dependencies

    private let auth: AuthService
    let profiles: ProfileRepository
    private let subscriptions: SubscriptionService
    private let credits: CreditService
    private let media: MediaUploader
    private let speech: SpeechTranscriber

    private var profileTask: Task<Void, Never>?
    private var entitlementTask: Task<Void, Never>?
    private var creditsTask: Task<Void, Never>?
    private var hasStarted = false

    /// The photoURL value the current `avatarURL` was resolved from, so
    /// repeat profile emissions don't re-resolve (and a stale resolution
    /// can't overwrite a newer one).
    private var resolvedPhotoKey: String?

    init(
        auth: AuthService,
        profiles: ProfileRepository,
        subscriptions: SubscriptionService,
        credits: CreditService,
        media: MediaUploader,
        speech: SpeechTranscriber
    ) {
        self.auth = auth
        self.profiles = profiles
        self.subscriptions = subscriptions
        self.credits = credits
        self.media = media
        self.speech = speech
    }

    /// Builds the edit-screen view model, sharing this VM's repositories.
    func makeEditViewModel() -> ProfileEditViewModel {
        ProfileEditViewModel(profiles: profiles, media: media, speech: speech)
    }

    deinit {
        profileTask?.cancel()
        entitlementTask?.cancel()
        creditsTask?.cancel()
    }

    // MARK: - Lifecycle

    /// Starts the profile + entitlement streams. Idempotent, since Profile stays
    /// mounted across tab switches.
    func start() {
        guard !hasStarted else { return }
        hasStarted = true

        profileTask = Task { [weak self] in
            guard let stream = self?.profiles.profile() else { return }
            for await profile in stream {
                guard let self, !Task.isCancelled else { return }
                self.apply(profile)
            }
        }

        entitlementTask = Task { [weak self] in
            guard let stream = self?.subscriptions.entitlementStream() else { return }
            for await entitlement in stream {
                guard let self, !Task.isCancelled else { return }
                self.entitlement = entitlement
            }
        }

        creditsTask = Task { [weak self] in
            guard let stream = self?.credits.balanceStream() else { return }
            for await balance in stream {
                guard let self, !Task.isCancelled else { return }
                self.creditBalance = balance
            }
        }
    }

    /// Merges a profile emission into local state. Editing lives on the pushed
    /// edit screen (`ProfileEditViewModel`); this VM only displays.
    private func apply(_ newProfile: UserProfile?) {
        profile = newProfile

        guard let newProfile else {
            avatarURL = nil
            resolvedPhotoKey = nil
            return
        }

        resolveAvatar(for: newProfile.photoURL)
    }

    // MARK: - Avatar

    /// Resolves `photoURL` into something AsyncImage can load. Journal-media
    /// style s3Keys go through the uploader; absolute web URLs (e.g. a
    /// provider photo seeded at first sign-in) are used directly.
    private func resolveAvatar(for photoURL: URL?) {
        guard let photoURL else {
            avatarURL = nil
            resolvedPhotoKey = nil
            return
        }
        let key = photoURL.absoluteString
        guard key != resolvedPhotoKey else { return }

        if photoURL.scheme == "http" || photoURL.scheme == "https" {
            resolvedPhotoKey = key
            avatarURL = photoURL
            return
        }
        Task { [weak self] in
            guard let self else { return }
            // `resolvedPhotoKey` is only set on success, so a failed
            // resolution never latches: the next emission retries. The avatar
            // is stored AES-encrypted, so it must be downloaded and decrypted to
            // a local plaintext file before AsyncImage can render it.
            guard let resolved = try? await self.media.localFileURL(for: key) else { return }
            // Only publish if the profile still points at this photo.
            if self.profile?.photoURL?.absoluteString == key {
                self.resolvedPhotoKey = key
                self.avatarURL = resolved
            }
        }
    }

    /// Uppercased initials for the avatar placeholder ("Demo User" → "DU").
    /// Empty when there's no name yet: the view falls back to a symbol.
    var initials: String {
        (profile?.displayName ?? "")
            .split(separator: " ")
            .prefix(2)
            .compactMap { $0.first.map(String.init) }
            .joined()
            .uppercased()
    }

    // MARK: - Subscription

    /// The Subscription row's value text: "Free plan" or the pro renewal.
    var subscriptionLabel: String {
        guard let entitlement, entitlement.isPro else { return "Free plan" }
        // "Pro" or "Max": the tier name, never a guess from the product id.
        let name = entitlement.tier == .proPlus ? SubscriptionTier.proPlus.displayName : SubscriptionTier.pro.displayName
        if let expiresAt = entitlement.expiresAt {
            return "\(name), paid through \(expiresAt.formatted(date: .abbreviated, time: .omitted))"
        }
        return name
    }

    var isPro: Bool {
        entitlement?.isPro == true
    }

    /// Where the Subscription row should send the user.
    ///
    /// Cross-platform manage (design 2026-08-23, section 3): where a
    /// subscription is billed decides who can cancel it. Apple requires an App
    /// Store subscription to be managed in the system sheet; a Web Billing
    /// subscription is ours and manages in RevenueCat's hosted portal; a
    /// promotional grant has no billing to manage at all.
    enum ManageDestination: Equatable {
        /// Not subscribed: show the paywall, which is the pre-existing behavior.
        case paywall
        /// StoreKit's manage-subscriptions sheet.
        case appStoreSheet
        /// RevenueCat's customer portal, opened in the browser.
        case portal(URL)
        /// Pro, but nothing the user can cancel from here.
        case notManageable
    }

    /// Pure routing, so the decision is testable without a view.
    ///
    /// The `notManageable` fallback is the whole reason this is not just a
    /// blind `showManageSubscriptions()` call: the SDK routes Apple against
    /// non-Apple by inspecting the management URL, but when that URL is nil it
    /// opens Apple's subscriptions page, which for a web subscriber is a screen
    /// that will never list their subscription.
    var manageDestination: ManageDestination {
        guard let entitlement, entitlement.isPro else { return .paywall }
        if entitlement.store.isApple { return .appStoreSheet }
        if entitlement.store == .promotional { return .notManageable }
        if let url = entitlement.managementURL { return .portal(url) }
        return .notManageable
    }

    /// Copy for the alert shown on `.notManageable`. Names no store: a granted
    /// plan and an unrecognized one both come down to the same instruction.
    var notManageableMessage: String {
        "Your Pro access was granted directly, so there is no subscription to manage here. Contact support if you need it changed."
    }

    /// Routes a Subscription row tap. Returns the destination the caller still
    /// has to present (paywall, portal URL, or the not-manageable alert); the
    /// App Store sheet is presented here because only the SDK can raise it.
    func manageSubscription() async -> ManageDestination {
        let destination = manageDestination
        if destination == .appStoreSheet {
            do {
                try await subscriptions.showManageSubscriptions()
            } catch {
                Self.logger.error("Manage subscriptions failed: \(error.localizedDescription, privacy: .public)")
                errorMessage = "Couldn't open your subscription settings. Try Settings > Apple Account > Subscriptions."
            }
        }
        return destination
    }

    // MARK: - Sign out / delete

    /// What the sign-out dialog says. Changes that have not reached the
    /// account's storage are never discarded, and never left unmentioned.
    struct SignOutPrompt: Equatable {
        var pending = 0

        var title: String { pending > 0 ? "Sign out with unsaved changes?" : "Sign out of Argo?" }
        var confirm: String { pending > 0 ? "Sign Out Anyway" : "Sign Out" }
        var cancel: String { pending > 0 ? "Stay Signed In" : "Cancel" }
        var message: String {
            guard pending > 0 else { return "Your journal stays safely in your account." }
            let changes = pending == 1 ? "1 change has" : "\(pending) changes have"
            return "\(changes) not reached your journal storage yet. Nothing is deleted: they stay on this iPhone and are saved the next time you sign in to this account here. To save them first, stay signed in while connected to the internet."
        }
    }

    @Published private(set) var signOutPrompt = SignOutPrompt()

    /// Count the changes still waiting on this device before the dialog is shown.
    func prepareSignOut(pending: () async -> Int) async {
        signOutPrompt = SignOutPrompt(pending: await pending())
    }

    func signOut() {
        do {
            try auth.signOut()
        } catch {
            Self.logger.error("Sign out failed: \(error.localizedDescription, privacy: .public)")
            errorMessage = "Sign out didn't work. Please try again."
        }
    }

    func deleteAccount(api: AccountDeletionAPI?, password: String?, afterDeletion: ((String) async -> Void)? = nil) async {
        guard !isDeletingAccount else { return }
        guard let api else {
            errorMessage = "Account deletion is unavailable. Please try again later."
            return
        }
        isDeletingAccount = true
        defer { isDeletingAccount = false }
        errorMessage = nil
        do {
            let account = auth.currentUserId
            let deletionProof = try await auth.reauthenticateForAccountDeletion(password: password)
            guard let account, auth.currentUserId == account else { throw AuthServiceError.notSignedIn }
            let response = try await api.startAccountDeletion(accountID: account, deletionProof: deletionProof)
            guard response.status == "completed" else {
                errorMessage = "Your account could not be deleted. Please try again or contact support."
                return
            }
            // The server has removed the sign-in and the account's data. Remove what this device holds.
            await afterDeletion?(account)
            try? auth.signOut()
        } catch AuthServiceError.cancelled {
            return
        } catch AuthServiceError.notImplemented(_) {
            errorMessage = "Reauthentication for this sign-in method isn't available yet. Please contact support."
        } catch {
            Self.logger.error("Account deletion request failed")
            errorMessage = "Your account could not be deleted. Please try again or contact support."
        }
    }

    // MARK: - Storage & Time

    var storageStats: UserProfile.StorageStats {
        profile?.storageStats ?? UserProfile.StorageStats()
    }

    var formattedTimeInApp: String {
        let total = profile?.totalMinutesInApp ?? 0
        guard total > 0 else { return "0 min" }
        if total < 60 { return "\(total) min" }
        let hours = total / 60
        let minutes = total % 60
        return minutes == 0 ? "\(hours) hr" : "\(hours) hr \(minutes) min"
    }

    // MARK: - Footer

    /// Marketing version from the bundle ("1.0.0").
    var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "-"
    }

    /// Build number from the bundle, useful when checking a test-device install.
    var appBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "-"
    }

    /// Short git commit SHA embedded at build time ("a1b2c3d" or "unknown").
    var gitCommit: String {
        Bundle.main.object(forInfoDictionaryKey: "GitCommitHash") as? String ?? "unknown"
    }
}


/// Removes what this device holds for an account the server has finished deleting.
@MainActor
enum AccountDeletionLocalCleanup {
    static func run(uid: String, services: AppServices) async {
        try? PersonalCallVoice.delete(for: uid)
        do {
            try SyncedKeychainStore().removeChecked(for: SyncedKeychainStore.account(forUserId: uid))
            services.keys.signOut(userId: uid)
            try services.uploads.removeOwned(userId: uid, stagingDirectory: ProxyMediaUploader.stagingDirectory())
            for draft in services.drafts.all() where draft.ownerUserId == uid { services.drafts.delete(draft.draftId) }
        } catch {
            Logger(subsystem: "com.konradgnat.luminalog", category: "AccountDeletion").error("Local cleanup after deletion failed")
        }
    }
}
