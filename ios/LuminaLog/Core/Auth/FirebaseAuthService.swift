import Foundation
import UIKit
import AuthenticationServices
import CryptoKit
import FirebaseAuth
import FirebaseCore
#if !os(visionOS)
import GoogleSignIn
#endif

/// `AuthService` backed by Firebase Auth, with interactive Sign in with
/// Apple (ASAuthorizationController) and Google Sign-In handshakes.
@MainActor
final class FirebaseAuthService: AuthService {

    /// SIWE connect->sign->verify/link orchestration, extracted so it is
    /// testable without a live `Auth.auth()` (see `WalletSignInFlowTests`).
    private let walletFlow: WalletSignInFlow?

    init(walletFlow: WalletSignInFlow?) {
        self.walletFlow = walletFlow
    }

    var currentUserId: String? {
        Auth.auth().currentUser?.uid
    }

    var currentUserInfo: AuthUserInfo? {
        guard let user = Auth.auth().currentUser else { return nil }
        return AuthUserInfo(
            displayName: user.displayName,
            email: user.email,
            photoURL: user.photoURL
        )
    }

    func authStateStream() -> AsyncStream<String?> {
        AsyncStream { continuation in
            let handle = Auth.auth().addStateDidChangeListener { _, user in
                continuation.yield(user?.uid)
            }
            continuation.onTermination = { _ in
                Auth.auth().removeStateDidChangeListener(handle)
            }
        }
    }

    // MARK: - Sign in with Apple

    func signInWithApple() async throws {
        // Raw nonce goes to Firebase; its SHA256 goes into the Apple request,
        // so Firebase can verify the identity token was minted for us.
        let rawNonce = Self.randomNonceString()

        let request = ASAuthorizationAppleIDProvider().createRequest()
        request.requestedScopes = [.fullName, .email]
        request.nonce = Self.sha256(rawNonce)

        guard let anchor = Self.keyWindow() else {
            throw AuthServiceError.missingPresenter
        }
        // The local strong reference keeps the coordinator alive across the
        // await (ASAuthorizationController does not retain its delegate).
        let coordinator = AppleSignInCoordinator(anchor: anchor)

        let authorization: ASAuthorization
        do {
            authorization = try await coordinator.performRequest(request)
        } catch let error as ASAuthorizationError where error.code == .canceled {
            throw AuthServiceError.cancelled
        }

        guard
            let appleCredential = authorization.credential as? ASAuthorizationAppleIDCredential,
            let tokenData = appleCredential.identityToken,
            let idToken = String(data: tokenData, encoding: .utf8)
        else {
            throw AuthServiceError.invalidCredential
        }

        // fullName is only delivered on the very first authorization; passing
        // it here lets Firebase set the user's display name on that sign-in.
        let credential = OAuthProvider.appleCredential(
            withIDToken: idToken,
            rawNonce: rawNonce,
            fullName: appleCredential.fullName
        )
        try await Auth.auth().signIn(with: credential)
    }

    // MARK: - Google Sign-In

    func signInWithGoogle() async throws {
        #if os(visionOS)
        let credential = try await googleCredential()
        try await Auth.auth().signIn(with: credential)
        #else
        guard let clientID = FirebaseApp.app()?.options.clientID else {
            throw AuthServiceError.notImplemented("Google Sign-In (no Firebase client ID)")
        }
        GIDSignIn.sharedInstance.configuration = GIDConfiguration(clientID: clientID)

        guard let presenter = Self.keyWindow()?.rootViewController else {
            throw AuthServiceError.missingPresenter
        }

        let result: GIDSignInResult
        do {
            result = try await GIDSignIn.sharedInstance.signIn(withPresenting: presenter)
        } catch let error as NSError where error.domain == kGIDSignInErrorDomain
            && error.code == GIDSignInError.canceled.rawValue {
            throw AuthServiceError.cancelled
        }

        guard let idToken = result.user.idToken?.tokenString else {
            throw AuthServiceError.invalidCredential
        }
        let credential = GoogleAuthProvider.credential(
            withIDToken: idToken,
            accessToken: result.user.accessToken.tokenString
        )
        try await Auth.auth().signIn(with: credential)
        #endif
    }

    // MARK: - Sign in with wallet (SIWE)

    func signInWithWallet() async throws {
        guard let walletFlow else { throw WalletConnectError.notConfigured }
        let token = try await walletFlow.signIn()
        try await Auth.auth().signIn(withCustomToken: token)
    }

    // MARK: - Email and password

    func signIn(email: String, password: String) async throws {
        if let problem = EmailCredentials.signInProblem(email: email, password: password) { throw problem }
        do {
            try await Auth.auth().signIn(withEmail: EmailCredentials.normalized(email), password: password)
        } catch {
            throw Self.mapEmailError(error)
        }
    }

    func createAccount(email: String, password: String) async throws {
        if let problem = EmailCredentials.createProblem(email: email, password: password) { throw problem }
        let result: AuthDataResult
        do {
            result = try await Auth.auth().createUser(withEmail: EmailCredentials.normalized(email), password: password)
        } catch {
            throw Self.mapEmailError(error)
        }
        // Best effort: an unverified address must not block the new account.
        try? await result.user.sendEmailVerification()
    }

    func sendPasswordReset(email: String) async throws {
        guard EmailCredentials.isValidEmail(email) else { throw AuthServiceError.emailInvalid }
        do {
            try await Auth.auth().sendPasswordReset(withEmail: EmailCredentials.normalized(email))
        } catch {
            let mapped = Self.mapEmailError(error)
            // An unknown address looks identical to success.
            if case AuthServiceError.wrongCredentials = mapped { return }
            throw mapped
        }
    }

    /// Firebase error to the app's own, with no detail that identifies whether
    /// an email has an account (Firebase reports both cases as invalid credential).
    nonisolated static func mapEmailError(_ error: Error) -> Error {
        let ns = error as NSError
        guard ns.domain == AuthErrorDomain, let code = AuthErrorCode(rawValue: ns.code) else { return error }
        switch code {
        case .invalidEmail: return AuthServiceError.emailInvalid
        case .weakPassword: return AuthServiceError.weakPassword
        case .wrongPassword, .userNotFound, .invalidCredential: return AuthServiceError.wrongCredentials
        case .emailAlreadyInUse: return AuthServiceError.emailAlreadyInUse
        case .userDisabled: return AuthServiceError.accountDisabled
        case .tooManyRequests: return AuthServiceError.tooManyAttempts
        case .networkError: return AuthServiceError.offline
        case .operationNotAllowed: return AuthServiceError.emailPasswordDisabled
        default: return error
        }
    }

    func linkWallet() async throws -> String {
        guard let walletFlow else { throw WalletConnectError.notConfigured }
        return try await walletFlow.link()
    }

    // MARK: - Sign out / delete

    func signOut() throws {
        #if !os(visionOS)
        GIDSignIn.sharedInstance.signOut()
        #endif
        try Auth.auth().signOut()
    }

    var accountDeletionRequiresPassword: Bool {
        Auth.auth().currentUser?.providerData.contains { $0.providerID == "password" } == true
    }

    func reauthenticateForAccountDeletion(password: String?) async throws -> String? {
        guard let user = Auth.auth().currentUser else { throw AuthServiceError.notSignedIn }
        let uid = user.uid
        let providers = Set(user.providerData.map(\.providerID))
        let credential: AuthCredential
        if providers.contains("password") {
            guard let email = user.email, let password, !password.isEmpty else { throw AuthServiceError.wrongCredentials }
            credential = EmailAuthProvider.credential(withEmail: email, password: password)
        } else if providers.contains("apple.com") {
            let rawNonce = Self.randomNonceString()
            let request = ASAuthorizationAppleIDProvider().createRequest()
            request.nonce = Self.sha256(rawNonce)
            guard let anchor = Self.keyWindow() else { throw AuthServiceError.missingPresenter }
            let coordinator = AppleSignInCoordinator(anchor: anchor)
            let authorization: ASAuthorization
            do { authorization = try await coordinator.performRequest(request) }
            catch let error as ASAuthorizationError where error.code == .canceled { throw AuthServiceError.cancelled }
            guard let apple = authorization.credential as? ASAuthorizationAppleIDCredential,
                  let data = apple.identityToken, let token = String(data: data, encoding: .utf8) else { throw AuthServiceError.invalidCredential }
            credential = OAuthProvider.appleCredential(withIDToken: token, rawNonce: rawNonce, fullName: apple.fullName)
        } else if providers.contains("google.com") {
        #if os(visionOS)
            credential = try await googleCredential()
        #else
            guard let clientID = FirebaseApp.app()?.options.clientID, let presenter = Self.keyWindow()?.rootViewController else { throw AuthServiceError.missingPresenter }
            GIDSignIn.sharedInstance.configuration = GIDConfiguration(clientID: clientID)
            let result: GIDSignInResult
            do { result = try await GIDSignIn.sharedInstance.signIn(withPresenting: presenter) }
            catch let error as NSError where error.domain == kGIDSignInErrorDomain && error.code == GIDSignInError.canceled.rawValue { throw AuthServiceError.cancelled }
            guard let token = result.user.idToken?.tokenString else { throw AuthServiceError.invalidCredential }
            credential = GoogleAuthProvider.credential(withIDToken: token, accessToken: result.user.accessToken.tokenString)
        #endif
        } else if providers.isEmpty {
            guard let walletFlow else { throw WalletConnectError.notConfigured }
            let proof = try await walletFlow.deletionProof()
            guard Auth.auth().currentUser?.uid == uid else { throw AuthServiceError.notSignedIn }
            return proof
        } else {
            throw AuthServiceError.notImplemented("Reauthentication for this sign-in method")
        }
        do { _ = try await user.reauthenticate(with: credential) }
        catch { throw Self.mapEmailError(error) }
        guard Auth.auth().currentUser?.uid == uid else { throw AuthServiceError.notSignedIn }
        _ = try await user.getIDToken(forcingRefresh: true)
        return nil
    }

    func deleteAccount() async throws {
        // The deletion job owns identity deletion; never delete the login alone.
        throw AuthServiceError.notImplemented("Account deletion service")
    }

    // MARK: - Helpers

    static func keyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
    }

    /// Cryptographically secure random nonce. The 64-character set divides
    /// 256 evenly, so masking the random byte introduces no modulo bias.
    private static func randomNonceString(length: Int = 32) -> String {
        let charset = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz-.")
        precondition(charset.count == 64)
        var bytes = [UInt8](repeating: 0, count: length)
        let status = SecRandomCopyBytes(kSecRandomDefault, length, &bytes)
        precondition(status == errSecSuccess, "Unable to generate a secure nonce.")
        return String(bytes.map { charset[Int($0 & 0x3F)] })
    }

    private static func sha256(_ input: String) -> String {
        SHA256.hash(data: Data(input.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

/// Bridges the delegate-based `ASAuthorizationController` flow into async/await.
/// Callbacks arrive on the main queue; the continuation is resumed exactly once.
final class AppleSignInCoordinator: NSObject,
    ASAuthorizationControllerDelegate,
    ASAuthorizationControllerPresentationContextProviding {

    private var continuation: CheckedContinuation<ASAuthorization, Error>?
    // ASAuthorizationController does not retain itself; store it here so it
    // stays alive until a delegate callback fires. Without this, cancel can
    // deallocate the controller before the callback, leaving the continuation
    // suspended forever and freezing the UI.
    private var controller: ASAuthorizationController?

    /// The window the provider sheet presents from, validated by the caller
    /// before the flow starts (no detached-anchor fallback).
    private let anchor: ASPresentationAnchor

    init(anchor: ASPresentationAnchor) {
        self.anchor = anchor
    }

    @MainActor
    func performRequest(_ request: ASAuthorizationAppleIDRequest) async throws -> ASAuthorization {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            let controller = ASAuthorizationController(authorizationRequests: [request])
            controller.delegate = self
            controller.presentationContextProvider = self
            self.controller = controller
            controller.performRequests()
        }
    }

    func authorizationController(
        controller: ASAuthorizationController,
        didCompleteWithAuthorization authorization: ASAuthorization
    ) {
        continuation?.resume(returning: authorization)
        continuation = nil
        self.controller = nil
    }

    func authorizationController(
        controller: ASAuthorizationController,
        didCompleteWithError error: Error
    ) {
        continuation?.resume(throwing: error)
        continuation = nil
        self.controller = nil
    }

    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        anchor
    }
}

/// `TokenProvider` that vends the signed-in Firebase user's ID token.
final class FirebaseTokenProvider: TokenProvider {

    func idToken(forceRefresh: Bool) async throws -> String {
        guard let user = Auth.auth().currentUser else {
            throw AuthServiceError.notSignedIn
        }
        return try await withCheckedThrowingContinuation { continuation in
            user.getIDTokenForcingRefresh(forceRefresh) { token, error in
                if let token {
                    continuation.resume(returning: token)
                } else {
                    continuation.resume(throwing: error ?? AuthServiceError.notSignedIn)
                }
            }
        }
    }
}

#if os(visionOS)
extension FirebaseAuthService {
    /// Use the system browser with the registered Google native client. Firebase
    /// validates the returned identity and owns the resulting account session.
    private func googleCredential() async throws -> AuthCredential {
        guard let client = FirebaseApp.app()?.options.clientID, !client.isEmpty,
              let window = Self.keyWindow() else { throw AuthServiceError.missingPresenter }
        let scheme = client.split(separator: ".").reversed().joined(separator: ".")
        let redirect = scheme + ":/oauthredirect"
        let state = Self.randomNonceString()
        let verifier = Self.randomNonceString(length: 64)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        var auth = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        auth.queryItems = [
            URLQueryItem(name: "client_id", value: client),
            URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: "openid email profile"),
            URLQueryItem(name: "prompt", value: "select_account"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256")
        ]
        guard let url = auth.url else { throw AuthServiceError.invalidCredential }
        let callback = try await GoogleBrowser(anchor: window).authorize(url, scheme: scheme)
        guard callback.scheme == scheme, callback.host == nil, callback.path == "/oauthredirect",
              let query = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems,
              query.filter({ $0.name == "state" }).map({ $0.value }) == [state]
        else { throw AuthServiceError.invalidCredential }
        if query.contains(where: { $0.name == "error" && $0.value == "access_denied" }) {
            throw AuthServiceError.cancelled
        }
        guard let code = query.first(where: { $0.name == "code" })?.value, !code.isEmpty else {
            throw AuthServiceError.invalidCredential
        }
        var form = URLComponents()
        form.queryItems = [
            URLQueryItem(name: "code", value: code),
            URLQueryItem(name: "client_id", value: client),
            URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "code_verifier", value: verifier),
            URLQueryItem(name: "grant_type", value: "authorization_code")
        ]
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = form.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        struct Tokens: Decodable { let id_token: String; let access_token: String }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let tokens = try? JSONDecoder().decode(Tokens.self, from: data) else {
            throw AuthServiceError.invalidCredential
        }
        return GoogleAuthProvider.credential(withIDToken: tokens.id_token, accessToken: tokens.access_token)
    }
}

@MainActor
private final class GoogleBrowser: NSObject, ASWebAuthenticationPresentationContextProviding {
    let anchor: UIWindow
    init(anchor: UIWindow) { self.anchor = anchor }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { anchor }

    func authorize(_ url: URL, scheme: String) async throws -> URL {
        defer { withExtendedLifetime(self) {} }
        return try await withCheckedThrowingContinuation { continuation in
            let browser = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) { result, error in
                if let result {
                    continuation.resume(returning: result)
                } else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
                    continuation.resume(throwing: AuthServiceError.cancelled)
                } else {
                    continuation.resume(throwing: AuthServiceError.invalidCredential)
                }
            }
            browser.presentationContextProvider = self
            if !browser.start() { continuation.resume(throwing: AuthServiceError.missingPresenter) }
        }
    }
}
#endif
