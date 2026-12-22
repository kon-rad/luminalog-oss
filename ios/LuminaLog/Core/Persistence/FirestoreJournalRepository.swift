import Foundation

/// Thrown when an encrypted write is attempted before the user's key is loaded.
enum CryptoUnavailableError: LocalizedError {
    case keyNotLoaded
    var errorDescription: String? {
        switch self {
        case .keyNotLoaded: return "Your secure key is not ready yet. Try again in a moment."
        }
    }
}
