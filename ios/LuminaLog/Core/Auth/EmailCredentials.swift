import Foundation

/// Pure validation for the email and password sign-in form. Kept free of
/// Firebase so it is unit-testable and shared by the view and the services.
enum EmailCredentials {

    /// Firebase accepts 6; 8 is the floor we ask for.
    static let minimumPasswordLength = 8

    /// Trim and lowercase; an email is case-insensitive in practice and Firebase
    /// normalises it, so we send one canonical form.
    static func normalized(_ email: String) -> String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// A deliberately loose shape check (one `@`, a dot in the domain, no
    /// spaces). The server is the real judge; this only catches typos.
    static func isValidEmail(_ email: String) -> Bool {
        let value = normalized(email)
        guard !value.contains(" "), value.count <= 254 else { return false }
        let parts = value.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[0].count <= 64 else { return false }
        let domain = parts[1]
        guard let dot = domain.lastIndex(of: "."),
              dot != domain.startIndex,
              domain.index(after: dot) != domain.endIndex,
              !domain.hasPrefix("."), !domain.contains("..") else { return false }
        return true
    }

    static func isValidPassword(_ password: String) -> Bool {
        password.count >= minimumPasswordLength
    }

    /// The first problem with a sign-in attempt, or nil if it can be submitted.
    /// Sign-in only needs a non-empty password: an existing password may predate
    /// the current length rule.
    static func signInProblem(email: String, password: String) -> AuthServiceError? {
        if !isValidEmail(email) { return .emailInvalid }
        if password.isEmpty { return .wrongCredentials }
        return nil
    }

    /// The first problem with a create-account attempt, or nil.
    static func createProblem(email: String, password: String) -> AuthServiceError? {
        if !isValidEmail(email) { return .emailInvalid }
        if !isValidPassword(password) { return .weakPassword }
        return nil
    }
}
