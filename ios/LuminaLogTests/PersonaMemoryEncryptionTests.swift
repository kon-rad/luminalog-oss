import CryptoKit
import XCTest
@testable import LuminaLog

@MainActor
final class PersonaMemoryEncryptionTests: XCTestCase {
    func testCiphertextIsBoundToAccountPersonaAndMemory() throws {
        let cipher = FieldCipher(key: SymmetricKey(size: .bits256))
        let context = try PersonaMemoryRepository.context(uid: "owner", personaID: "persona-a", memoryID: "memory-a")
        let encrypted = try cipher.encrypt("private memory", context: context)
        XCTAssertEqual(try cipher.decrypt(encrypted, context: context), "private memory")
        for alternative in [("other", "persona-a", "memory-a"), ("owner", "persona-b", "memory-a"), ("owner", "persona-a", "memory-b")] {
            let wrong = try PersonaMemoryRepository.context(uid: alternative.0, personaID: alternative.1, memoryID: alternative.2)
            XCTAssertThrowsError(try cipher.decrypt(encrypted, context: wrong))
        }
    }

    func testInvalidPathIdentifiersAreRejected() {
        XCTAssertThrowsError(try PersonaMemoryRepository.context(uid: "owner", personaID: "other/persona", memoryID: "memory"))
        XCTAssertThrowsError(try PersonaMemoryRepository.context(uid: "owner", personaID: "", memoryID: "memory"))
    }
}
