import AppKit
import AuthenticationServices
import Foundation

/// Errors from the wallet-connect layer (mirrors iOS `WalletConnectService.swift`).
enum WalletConnectError: LocalizedError {
    case notConfigured
    case cancelled
    case noActiveSession
    case signRejected
    case invalidResponse
    case timeout

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "Wallet connect is not configured."
        case .cancelled: return "Wallet connection was cancelled."
        case .noActiveSession: return "No wallet is connected."
        case .signRejected: return "The wallet declined to sign."
        case .invalidResponse: return "The wallet returned an unexpected response."
        case .timeout: return "The wallet did not respond in time."
        }
    }
}

/// Wallet-connect session + raw `personal_sign` primitive, shared by SIWE
/// sign-in/link and EOA key-wrap derivation.
@MainActor
protocol WalletConnectService: AnyObject {
    var connectedAddress: String? { get }
    func connect() async throws
    func disconnect() async throws
    func personalSign(message: String) async throws -> String
}

/// Native macOS SIWE wallet service using `ASWebAuthenticationSession` browser
/// handoff to `myargoquest.com/wallet-handoff` and returning to the app's
/// `com.konradgnat.luminalog://wallet-callback` custom URL scheme.
///
/// Works with any browser-installed EIP-1193 wallet (MetaMask, Rabby, Rainbow,
/// Coinbase Wallet, Frame) without depending on UIKit-only `ReownAppKit`.
@MainActor
final class MacWalletConnectService: NSObject, WalletConnectService, ASWebAuthenticationPresentationContextProviding {

    static let callbackScheme = "com.konradgnat.luminalog"
    static let callbackURLString = "\(callbackScheme)://wallet-callback"

    private let webBaseURL: URL
    private(set) var connectedAddress: String?
    private var activeSession: ASWebAuthenticationSession?

    init(webBaseURL: URL) {
        self.webBaseURL = webBaseURL
        super.init()
    }

    func connect() async throws {
        if connectedAddress != nil { return }
        let state = Self.randomState()
        let url = try buildHandoffURL(action: "connect", state: state, address: nil, message: nil)
        let callbackURL = try await runAuthSession(url: url)
        let query = Self.queryMap(from: callbackURL)
        guard query["state"] == state else { throw WalletConnectError.invalidResponse }
        if let err = query["error"], !err.isEmpty {
            throw err == "rejected" ? WalletConnectError.signRejected : WalletConnectError.cancelled
        }
        guard let address = query["address"], Self.isValidEthereumAddress(address) else {
            throw WalletConnectError.invalidResponse
        }
        connectedAddress = address
    }

    func disconnect() async throws {
        connectedAddress = nil
        activeSession?.cancel()
        activeSession = nil
    }

    func personalSign(message: String) async throws -> String {
        guard let address = connectedAddress else { throw WalletConnectError.noActiveSession }
        let state = Self.randomState()
        let encodedMessage = Self.base64URLEncode(Data(message.utf8))
        let url = try buildHandoffURL(action: "sign", state: state, address: address, message: encodedMessage)
        let callbackURL = try await runAuthSession(url: url)
        let query = Self.queryMap(from: callbackURL)
        guard query["state"] == state else { throw WalletConnectError.invalidResponse }
        if let err = query["error"], !err.isEmpty {
            throw err == "rejected" ? WalletConnectError.signRejected : WalletConnectError.cancelled
        }
        guard let signature = query["signature"], Self.isValidHexSignature(signature) else {
            throw WalletConnectError.invalidResponse
        }
        return signature
    }

    // MARK: - ASWebAuthenticationPresentationContextProviding

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first ?? NSWindow()
    }

    // MARK: - Helpers

    private func runAuthSession(url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(
                url: url,
                callbackURLScheme: Self.callbackScheme
            ) { [weak self] callbackURL, error in
                Task { @MainActor in
                    self?.activeSession = nil
                    if let error = error as? ASWebAuthenticationSessionError,
                       error.code == .canceledLogin {
                        continuation.resume(throwing: WalletConnectError.cancelled)
                    } else if let error {
                        continuation.resume(throwing: error)
                    } else if let callbackURL {
                        continuation.resume(returning: callbackURL)
                    } else {
                        continuation.resume(throwing: WalletConnectError.invalidResponse)
                    }
                }
            }
            session.presentationContextProvider = self
            // Allow browser extensions (MetaMask/Rabby) to stay logged in across sessions.
            session.prefersEphemeralWebBrowserSession = false
            self.activeSession = session
            if !session.start() {
                self.activeSession = nil
                continuation.resume(throwing: WalletConnectError.notConfigured)
            }
        }
    }

    private func buildHandoffURL(
        action: String,
        state: String,
        address: String?,
        message: String?
    ) throws -> URL {
        var components = URLComponents(url: webBaseURL.appendingPathComponent("wallet-handoff"), resolvingAgainstBaseURL: false)
        var items = [
            URLQueryItem(name: "action", value: action),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "callback", value: Self.callbackURLString),
        ]
        if let address { items.append(URLQueryItem(name: "address", value: address)) }
        if let message { items.append(URLQueryItem(name: "message", value: message)) }
        components?.queryItems = items
        guard let url = components?.url else { throw WalletConnectError.notConfigured }
        return url
    }

    static func queryMap(from url: URL) -> [String: String] {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems else { return [:] }
        var map: [String: String] = [:]
        for item in items {
            if let value = item.value { map[item.name] = value }
        }
        return map
    }

    static func isValidEthereumAddress(_ address: String) -> Bool {
        guard address.count == 42, address.hasPrefix("0x") else { return false }
        return address.dropFirst(2).allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    static func isValidHexSignature(_ signature: String) -> Bool {
        guard signature.hasPrefix("0x"), signature.count >= 132 else { return false }
        return signature.dropFirst(2).allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func randomState() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "Unable to generate CSRF state.")
        return base64URLEncode(Data(bytes))
    }
}

/// Orchestrates "connect (if needed) -> fetch nonce -> build SIWE message ->
/// sign -> call the server" for sign-in, link, and deletion reauth.
@MainActor
final class WalletSignInFlow {
    private let wallet: WalletConnectService
    private let authClient: SIWEAuthClient
    private let chainId: Int

    init(wallet: WalletConnectService, authClient: SIWEAuthClient, chainId: Int = 1) {
        self.wallet = wallet
        self.authClient = authClient
        self.chainId = chainId
    }

    func signIn() async throws -> String {
        let address = try await connectedAddress()
        let (message, signature) = try await signSIWEMessage(address: address)
        return try await authClient.verify(message: message, signature: signature)
    }

    func link() async throws -> String {
        let address = try await connectedAddress()
        let (message, signature) = try await signSIWEMessage(address: address)
        return try await authClient.link(message: message, signature: signature)
    }

    func deletionProof() async throws -> String {
        let address = try await connectedAddress()
        let (message, signature) = try await signSIWEMessage(address: address)
        return try await authClient.deletionProof(message: message, signature: signature)
    }

    private func connectedAddress() async throws -> String {
        if let address = wallet.connectedAddress { return address }
        try await wallet.connect()
        guard let address = wallet.connectedAddress else { throw WalletConnectError.noActiveSession }
        return address
    }

    private func signSIWEMessage(address: String) async throws -> (message: String, signature: String) {
        let nonce = try await authClient.fetchNonce()
        let message = SIWEMessageBuilder.build(nonce: nonce, address: address, chainId: chainId)
        let signature = try await wallet.personalSign(message: message)
        return (message, signature)
    }
}
