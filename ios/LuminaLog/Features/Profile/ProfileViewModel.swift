import Foundation
import OSLog
import Security

struct AccountDeletionResponse: Decodable { let status: String; var receipt: String? = nil }
private struct AccountDeletionRequest: Encodable { let deletionProof: String? }
protocol AccountDeletionAPI {
    func startAccountDeletion(accountID: String, deletionProof: String?) async throws -> AccountDeletionResponse
    func accountDeletionStatus(accountID: String) async throws -> AccountDeletionResponse
}
extension AccountDeletionAPI {
    func accountDeletionStatus(accountID: String) async throws -> AccountDeletionResponse {
        throw AuthServiceError.notImplemented("Account deletion status")
    }
}
extension ProxyAPIClient: AccountDeletionAPI {
    func startAccountDeletion(accountID: String, deletionProof: String?) async throws -> AccountDeletionResponse {
        let response: AccountDeletionResponse = try await ProxyAPIClient.$retrievalAccount.withValue(accountID) {
            try await post(path: "/v1/account/deletion", body: AccountDeletionRequest(deletionProof: deletionProof))
        }
        guard let receipt = response.receipt, !receipt.isEmpty else { throw AccountDeletionReceiptError.missing }
        do { try await AccountDeletionReceipts.shared.save(receipt, accountID: accountID) }
        catch { throw AccountDeletionReceiptError.persistence }
        return response
    }
    func accountDeletionStatus(accountID: String) async throws -> AccountDeletionResponse {
        try await ProxyAPIClient.$retrievalAccount.withValue(accountID) {
            try await get(path: "/v1/account/deletion")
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
    @Published var deletionStatusMessage: String?
    var accountDeletionRequiresPassword: Bool { auth.accountDeletionRequiresPassword }
    @Published var errorMessage: String?

    // MARK: Dependencies

    private let auth: AuthService
    let profiles: ProfileRepository
    private let subscriptions: SubscriptionService
    private let credits: CreditService
    private let media: MediaUploader
    private let speech: SpeechTranscriber

    private var deletionPollingTask: Task<Void, Never>?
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
        deletionPollingTask?.cancel()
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
        if let expiresAt = entitlement.expiresAt {
            return "Pro, renews \(expiresAt.formatted(date: .abbreviated, time: .omitted))"
        }
        return "Pro"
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

    func signOut() {
        do {
            try auth.signOut()
        } catch {
            Self.logger.error("Sign out failed: \(error.localizedDescription, privacy: .public)")
            errorMessage = "Sign out didn't work. Please try again."
        }
    }

    func deleteAccount(api: AccountDeletionAPI?, password: String?) async {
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
            switch response.status {
            case "completed": deletionStatusMessage = "Your account deletion has completed."
            case "failed": errorMessage = "Your deletion request needs attention. Please contact support."
            case "pending", "running", "waiting":
                deletionStatusMessage = "Your deletion request has been received and is being processed. Some data may take longer to remove."
                startDeletionPolling(api: api, accountID: account)
            default: errorMessage = "Your deletion request returned an unexpected status. Please contact support."
            }
        } catch is AccountDeletionReceiptError {
            errorMessage = "Your request may have been accepted, but its status could not be saved on this device. Contact support."
        } catch AuthServiceError.cancelled {
            return
        } catch AuthServiceError.notImplemented(_) {
            errorMessage = "Reauthentication for this sign-in method isn't available yet. Please contact support."
        } catch {
            Self.logger.error("Account deletion request failed")
            errorMessage = "Your deletion request couldn't be started. Please try again or contact support."
        }
    }

    /// Poll only while this account remains signed in. Status lookup does not
    /// delete local data; completion may happen after the session ends.
    private func startDeletionPolling(api: AccountDeletionAPI, accountID: String) {
        deletionPollingTask?.cancel()
        deletionPollingTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 10_000_000_000) } catch { return }
                guard let self, self.auth.currentUserId == accountID else { return }
                if await self.refreshDeletionStatus(api: api, accountID: accountID) { return }
            }
        }
    }

    @discardableResult
    func refreshDeletionStatus(api: AccountDeletionAPI, accountID: String) async -> Bool {
        guard auth.currentUserId == accountID else { return true }
        do {
            let response = try await api.accountDeletionStatus(accountID: accountID)
            guard auth.currentUserId == accountID else { return true }
            if response.status == "completed" {
                deletionStatusMessage = "Your account deletion has completed."
                return true
            }
            if response.status == "failed" {
                errorMessage = "Your deletion request needs attention. Please contact support."
                return true
            }
        } catch {
            // No completion claim when status cannot be verified.
        }
        return false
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


/// Status-only deletion capabilities. Stored in device-only Keychain; never logged.
enum AccountDeletionReceiptError: Error { case missing, persistence, corrupt }

@MainActor
final class AccountDeletionReceipts {
    static let shared = AccountDeletionReceipts()
    private let service = "com.konradgnat.luminalog.deletion.receipts"
    private let account = "pending"
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    func all() throws -> [String: String] {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        if status == errSecItemNotFound { return [:] }
        guard status == errSecSuccess, let data = item as? Data else { throw AccountDeletionReceiptError.persistence }
        do { return try JSONDecoder().decode([String: String].self, from: data) }
        catch { throw AccountDeletionReceiptError.corrupt }
    }

    private func write(_ records: [String: String]) throws {
        let data = try JSONEncoder().encode(records)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var q = query
            q[kSecValueData as String] = data
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(q as CFDictionary, nil) == errSecSuccess else { throw AccountDeletionReceiptError.persistence }
        } else if status != errSecSuccess { throw AccountDeletionReceiptError.persistence }
    }

    func save(_ receipt: String, accountID: String) throws {
        var records = try all(); records[accountID] = receipt; try write(records)
    }
    func remove(accountID: String, ifMatching receipt: String) throws {
        var records = try all()
        guard records[accountID] == receipt else { return }
        records.removeValue(forKey: accountID); try write(records)
    }
}

private final class RejectDeletionRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

/// Runs on app launch/foreground and uses the status-only receipt after sign-out.
@MainActor
enum AccountDeletionRecovery {
    static func check(services: AppServices) async {
        guard let records = try? AccountDeletionReceipts.shared.all(), !records.isEmpty else { return }
        guard AppConfig.proxyBaseURL.scheme?.lowercased() == "https" else { return }
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config, delegate: RejectDeletionRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        for (uid, receipt) in records {
            var request = URLRequest(url: AppConfig.proxyBaseURL.appendingPathComponent("v1/account/deletion"))
            request.httpMethod = "GET"
            request.setValue(receipt, forHTTPHeaderField: "X-Deletion-Receipt")
            do {
                let (data, response) = try await session.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      try JSONDecoder().decode(AccountDeletionResponse.self, from: data).status == "completed" else { continue }
                // Only a confirmed completion may erase the account's device keys.
                try SyncedKeychainStore().removeChecked(for: SyncedKeychainStore.account(forUserId: uid))
                services.keys.signOut(userId: uid)
                try services.uploads.removeOwned(userId: uid, stagingDirectory: ProxyMediaUploader.stagingDirectory())
                for draft in services.drafts.all() where draft.ownerUserId == uid { services.drafts.delete(draft.draftId) }
                guard !services.drafts.all().contains(where: { $0.ownerUserId == uid }) else { continue }
                try AccountDeletionReceipts.shared.remove(accountID: uid, ifMatching: receipt)
            } catch {
                // Keep the receipt for a future retry; never log the capability.
                continue
            }
        }
    }
}
