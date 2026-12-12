import Foundation

enum AIModelSettingsError: LocalizedError {
    case signedOut, accountChanged

    var errorDescription: String? {
        switch self {
        case .signedOut: return "Sign in to continue."
        case .accountChanged: return "Your account changed. Reopen the screen and try again."
        }
    }
}

/// Binds AI requests to the signed-in account. There is no model selection:
/// every request uses the global hosted model (DeepSeek V4.1 Flash Uncensored),
/// so no provider, model or key headers are ever sent.
/// The account lookup is live, never a UID captured when the app launched.
final class AIModelSettingsStore {
    private let currentUserID: () -> String?

    init(currentUserID: @escaping () -> String?) {
        self.currentUserID = currentUserID
    }

    var accountID: String? { currentUserID().flatMap { $0.isEmpty ? nil : $0 } }

    func requireAccount(_ expected: String?) throws -> String {
        guard accountID == expected else { throw AIModelSettingsError.accountChanged }
        guard let expected else { throw AIModelSettingsError.signedOut }
        return expected
    }

    /// Verifies the account has not changed. Returns no override headers.
    func headers(for account: String?) throws -> [String: String] {
        guard account != nil else {
            guard accountID == nil else { throw AIModelSettingsError.accountChanged }
            return [:]
        }
        _ = try requireAccount(account)
        return [:]
    }
}
