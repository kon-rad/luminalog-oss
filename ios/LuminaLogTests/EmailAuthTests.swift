import XCTest
import FirebaseAuth
@testable import LuminaLog

final class EmailCredentialsTests: XCTestCase {

    func testNormalizesCaseAndWhitespace() {
        XCTAssertEqual(EmailCredentials.normalized("  Mara.Voss@Example.COM \n"), "mara.voss@example.com")
    }

    func testAcceptsOrdinaryAddresses() {
        for email in ["a@b.co", "mara.voss+demo@example.com", " Mara@Example.com ", "x@sub.domain.org"] {
            XCTAssertTrue(EmailCredentials.isValidEmail(email), email)
        }
    }

    func testRejectsMalformedAddresses() {
        for email in ["", "plain", "@example.com", "a@", "a@b", "a@b.", "a@.com", "a b@c.com", "a@@b.com", "a@b..com", "a@b@c.com"] {
            XCTAssertFalse(EmailCredentials.isValidEmail(email), email)
        }
    }

    func testPasswordLengthRuleOnlyAppliesToCreate() {
        XCTAssertNil(EmailCredentials.signInProblem(email: "a@b.co", password: "short"))
        guard case .weakPassword? = EmailCredentials.createProblem(email: "a@b.co", password: "short") else {
            return XCTFail("expected weakPassword")
        }
        XCTAssertNil(EmailCredentials.createProblem(email: "a@b.co", password: "long-enough"))
    }

    func testEmptyPasswordNeverSubmitsAndBadEmailWinsFirst() {
        guard case .wrongCredentials? = EmailCredentials.signInProblem(email: "a@b.co", password: "") else {
            return XCTFail("expected wrongCredentials")
        }
        guard case .emailInvalid? = EmailCredentials.createProblem(email: "nope", password: "x") else {
            return XCTFail("expected emailInvalid")
        }
    }
}

final class FirebaseEmailErrorMappingTests: XCTestCase {

    private func firebase(_ code: AuthErrorCode) -> NSError {
        NSError(domain: AuthErrorDomain, code: code.rawValue)
    }

    func testMapsKnownCodes() {
        let cases: [(AuthErrorCode, AuthServiceError)] = [
            (.invalidEmail, .emailInvalid), (.weakPassword, .weakPassword),
            (.wrongPassword, .wrongCredentials), (.userNotFound, .wrongCredentials), (.invalidCredential, .wrongCredentials),
            (.emailAlreadyInUse, .emailAlreadyInUse), (.userDisabled, .accountDisabled),
            (.tooManyRequests, .tooManyAttempts), (.networkError, .offline), (.operationNotAllowed, .emailPasswordDisabled),
        ]
        for (code, expected) in cases {
            let mapped = FirebaseAuthService.mapEmailError(firebase(code))
            XCTAssertEqual(mapped.localizedDescription, expected.localizedDescription, "\(code)")
        }
    }

    func testWrongPasswordAndUnknownUserAreIndistinguishable() {
        let a = FirebaseAuthService.mapEmailError(firebase(.wrongPassword)).localizedDescription
        let b = FirebaseAuthService.mapEmailError(firebase(.userNotFound)).localizedDescription
        XCTAssertEqual(a, b)
    }

    func testUnknownErrorsPassThrough() {
        let other = NSError(domain: "other", code: 7, userInfo: [NSLocalizedDescriptionKey: "boom"])
        XCTAssertEqual(FirebaseAuthService.mapEmailError(other).localizedDescription, "boom")
    }
}

@MainActor
final class MockEmailAuthTests: XCTestCase {

    func testCreateThenSignInRoundTrip() async throws {
        let auth = MockAuthService()
        try await auth.createAccount(email: "Mara@Example.com", password: "correct-horse")
        let uid = try XCTUnwrap(auth.currentUserId)
        try auth.signOut()
        XCTAssertNil(auth.currentUserId)
        try await auth.signIn(email: " mara@example.com ", password: "correct-horse")
        XCTAssertEqual(auth.currentUserId, uid)
    }

    func testWrongPasswordAndUnknownEmailFail() async {
        let auth = MockAuthService()
        try? await auth.createAccount(email: "a@b.co", password: "correct-horse")
        try? auth.signOut()
        for (email, password) in [("a@b.co", "wrong-pass"), ("nobody@b.co", "correct-horse")] {
            do { try await auth.signIn(email: email, password: password); XCTFail("should fail") }
            catch AuthServiceError.wrongCredentials { /* expected */ }
            catch { XCTFail("\(error)") }
        }
        XCTAssertNil(auth.currentUserId)
    }

    func testDuplicateAndWeakPasswordRejected() async throws {
        let auth = MockAuthService()
        try await auth.createAccount(email: "a@b.co", password: "correct-horse")
        do { try await auth.createAccount(email: "A@B.co", password: "correct-horse"); XCTFail() }
        catch AuthServiceError.emailAlreadyInUse { }
        do { try await auth.createAccount(email: "c@d.co", password: "short"); XCTFail() }
        catch AuthServiceError.weakPassword { }
    }

    func testPasswordResetNormalizesAndValidates() async throws {
        let auth = MockAuthService()
        try await auth.sendPasswordReset(email: " A@B.co ")
        XCTAssertEqual(auth.passwordResetRequests, ["a@b.co"])
        do { try await auth.sendPasswordReset(email: "nope"); XCTFail() }
        catch AuthServiceError.emailInvalid { }
    }
}
