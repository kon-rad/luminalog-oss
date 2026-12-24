import AppKit
import CryptoKit
import XCTest
@testable import LuminaLog

@MainActor
final class ArgoMacParityTests: XCTestCase {

    // MARK: - Zero-knowledge crypto parity

    func testFieldCipherRoundTripMatchesCrossClientContract() throws {
        let key = SymmetricKey(size: .bits256)
        let cipher = FieldCipher(key: key)
        let plaintext = "Morning reflection from macOS — 1:1 with iOS."
        let aad = "journals.content"

        let encrypted = try cipher.encrypt(plaintext, context: aad)
        XCTAssertEqual(encrypted.firestoreData["v"] as? Int, 1)
        XCTAssertEqual(encrypted.firestoreData["alg"] as? String, "A256GCM")
        XCTAssertEqual(encrypted.iv.count, 12)
        XCTAssertEqual(encrypted.tag.count, 16)

        let decrypted = try cipher.decrypt(encrypted, context: aad)
        XCTAssertEqual(decrypted, plaintext)

        // Mismatched AAD must fail closed.
        XCTAssertThrowsError(try cipher.decrypt(encrypted, context: "journals.title"))
    }

    func testRecoveryCodeGenerationAndKeyDerivationAreDeterministic() throws {
        let code = RecoveryCode.generate()
        let kek1 = try RecoveryCode.deriveKEK(from: code)
        let kek2 = try RecoveryCode.deriveKEK(from: code.lowercased().replacingOccurrences(of: "-", with: " "))
        XCTAssertEqual(
            kek1.withUnsafeBytes { Data($0) },
            kek2.withUnsafeBytes { Data($0) }
        )
    }

    // MARK: - Browser-handoff SIWE validation

    func testMacWalletConnectValidationHelpers() {
        XCTAssertTrue(MacWalletConnectService.isValidEthereumAddress("0x742d35Cc6634C0532925a3b844Bc454e4438f44e"))
        XCTAssertFalse(MacWalletConnectService.isValidEthereumAddress("742d35Cc6634C0532925a3b844Bc454e4438f44e"))
        XCTAssertFalse(MacWalletConnectService.isValidEthereumAddress("0x1234"))

        let validSig = "0x" + String(repeating: "ab", count: 65)
        XCTAssertTrue(MacWalletConnectService.isValidHexSignature(validSig))
        XCTAssertFalse(MacWalletConnectService.isValidHexSignature("0x1234"))

        let url = URL(string: "com.konradgnat.luminalog://wallet-callback?action=connect&state=abc123&address=0x742d35Cc6634C0532925a3b844Bc454e4438f44e")!
        let map = MacWalletConnectService.queryMap(from: url)
        XCTAssertEqual(map["action"], "connect")
        XCTAssertEqual(map["state"], "abc123")
        XCTAssertEqual(map["address"], "0x742d35Cc6634C0532925a3b844Bc454e4438f44e")

        XCTAssertEqual(MacWalletConnectService.base64URLEncode(Data("hello?".utf8)), "aGVsbG8_")
    }

    func testWalletSignInFlowOrchestrationOnMac() async throws {
        final class FakeWallet: WalletConnectService {
            var connectedAddress: String?
            var signedMessages: [String] = []
            func connect() async throws { connectedAddress = "0x742d35Cc6634C0532925a3b844Bc454e4438f44e" }
            func disconnect() async throws { connectedAddress = nil }
            func personalSign(message: String) async throws -> String {
                signedMessages.append(message)
                return "0x" + String(repeating: "cd", count: 65)
            }
        }
        final class FakeSIWEClient: SIWEAuthClient {
            func fetchNonce() async throws -> String { "testnonce12345678" }
            func verify(message: String, signature: String) async throws -> String { "firebase-custom-token-mac" }
            func link(message: String, signature: String) async throws -> String { "0x742d35cc6634c0532925a3b844bc454e4438f44e" }
            func deletionProof(message: String, signature: String) async throws -> String { "proof-token" }
        }

        let wallet = FakeWallet()
        let flow = WalletSignInFlow(wallet: wallet, authClient: FakeSIWEClient())
        let token = try await flow.signIn()
        XCTAssertEqual(token, "firebase-custom-token-mac")
        XCTAssertEqual(wallet.signedMessages.count, 1)
        XCTAssertTrue(wallet.signedMessages[0].contains("testnonce12345678"))
    }

    // MARK: - Theme tokens & macOS image shims

    func testAllBundledThemesDecodeAndRotateHueWithoutUIKit() {
        let catalog = ThemeCatalog.shared
        XCTAssertEqual(catalog.all.count, ThemeCatalog.bundledIds.count)
        for theme in catalog.all {
            let rotated = theme.colors.accent.rotatingHue(byDegrees: -25)
            XCTAssertTrue((0...1).contains(rotated.red))
            XCTAssertTrue((0...1).contains(rotated.green))
            XCTAssertTrue((0...1).contains(rotated.blue))
        }
    }

    func testPlatformImageResizeAndJPEGExportOnMac() {
        let image = NSImage(size: NSSize(width: 400, height: 200))
        image.lockFocus()
        NSColor.systemOrange.setFill()
        NSRect(x: 0, y: 0, width: 400, height: 200).fill()
        image.unlockFocus()

        let resized = image.platformResized(to: CGSize(width: 100, height: 50))
        XCTAssertEqual(Int(resized.size.width), 100)
        XCTAssertEqual(Int(resized.size.height), 50)

        let jpeg = resized.platformJPEGData(compressionQuality: 0.8)
        XCTAssertNotNil(jpeg)
        XCTAssertGreaterThan(jpeg?.count ?? 0, 100)
    }

    func testDemoServicesBootCleanlyOnMac() {
        let services = AppServices.mocks(signedIn: true)
        XCTAssertNotNil(services.auth.currentUserId)
        XCTAssertEqual(AppTab.allCases.count, 4)
    }
}
