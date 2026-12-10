import Foundation

/// Errors common to authentication implementations.
enum AuthServiceError: LocalizedError {
    case notSignedIn
    case notImplemented(String)
    /// The user dismissed the provider's sign-in sheet. Not surfaced as an error.
    case cancelled
    /// The provider returned a credential we could not verify.
    case invalidCredential
    /// No window/view controller was available to present the sign-in UI.
    case missingPresenter
    /// The server rejected the SIWE signature or nonce.
    case walletVerificationFailed
    /// Email and password sign-in. Messages are deliberately generic where an
    /// exact reason would let someone probe which emails have accounts.
    case emailInvalid
    case weakPassword
    case wrongCredentials
    case emailAlreadyInUse
    case accountDisabled
    case tooManyAttempts
    case offline
    case emailPasswordDisabled

    var errorDescription: String? {
        switch self {
        case .notSignedIn:
            return "You are not signed in."
        case .notImplemented(let what):
            return "\(what) is not wired up yet."
        case .cancelled:
            return "Sign-in was cancelled."
        case .invalidCredential:
            return "We couldn't verify that sign-in. Please try again."
        case .missingPresenter:
            return "Couldn't open the sign-in screen. Please try again."
        case .walletVerificationFailed:
            return "We couldn't verify that wallet. Please try again."
        case .emailInvalid:
            return "Enter a valid email address."
        case .weakPassword:
            return "Use a password with at least \(EmailCredentials.minimumPasswordLength) characters."
        case .wrongCredentials:
            return "That email and password don't match. Try again, or reset your password."
        case .emailAlreadyInUse:
            return "An account with that email already exists. Sign in instead, or reset your password."
        case .accountDisabled:
            return "This account has been disabled. Contact support."
        case .tooManyAttempts:
            return "Too many attempts. Wait a few minutes and try again."
        case .offline:
            return "You appear to be offline. Check your connection and try again."
        case .emailPasswordDisabled:
            return "Email sign-in isn't available right now. Use Apple or Google instead."
        }
    }
}

/// Display info for the signed-in user as reported by the auth provider.
/// Read after sign-in to seed the `users/{uid}` document.
struct AuthUserInfo: Equatable, Sendable {
    var displayName: String?
    var email: String?
    var photoURL: URL?

    init(displayName: String? = nil, email: String? = nil, photoURL: URL? = nil) {
        self.displayName = displayName
        self.email = email
        self.photoURL = photoURL
    }
}

/// Authentication session — Firebase Auth in production, an in-memory mock in demo mode.
@MainActor
protocol AuthService: AnyObject {

    /// The signed-in user's uid, or nil when signed out.
    var currentUserId: String? { get }

    /// Provider-reported display info for the signed-in user; nil when signed out.
    var currentUserInfo: AuthUserInfo? { get }

    /// Emits the current uid immediately, then on every auth state change.
    func authStateStream() -> AsyncStream<String?>

    /// Sign in with Apple — runs the interactive ASAuthorization handshake.
    func signInWithApple() async throws

    /// Sign in with Google — runs the interactive GoogleSignIn handshake.
    func signInWithGoogle() async throws

    /// Sign in (or wallet-first sign up) with a connected Ethereum wallet via
    /// SIWE. Mints a new uid only if this address has never linked before
    /// (server-side, spec §5.1): this call never changes an existing uid.
    func signInWithWallet() async throws

    /// Sign in with an existing email and password account.
    func signIn(email: String, password: String) async throws

    /// Create an email and password account and sign in. Sends a verification
    /// email on a best-effort basis; verification does not gate access.
    func createAccount(email: String, password: String) async throws

    /// Send a password reset email. Succeeds silently for unknown addresses so
    /// the screen never reveals which emails have accounts.
    func sendPasswordReset(email: String) async throws

    /// Link a wallet to the ALREADY signed-in account. Returns the linked
    /// address. Throws if the address is already linked to a different account.
    func linkWallet() async throws -> String

    func signOut() throws

    /// Legacy entry point; live deletion is a server-owned account deletion job.
    func deleteAccount() async throws
    var accountDeletionRequiresPassword: Bool { get }
    func reauthenticateForAccountDeletion(password: String?) async throws -> String?
}

extension AuthService {
    var accountDeletionRequiresPassword: Bool { false }
    func reauthenticateForAccountDeletion(password: String?) async throws -> String? {
        throw AuthServiceError.notImplemented("Account reauthentication")
    }
}
