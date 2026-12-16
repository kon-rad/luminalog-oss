import XCTest
@testable import LuminaLog

final class JournalStorageLocationTests: XCTestCase {

    func testAccountOnFirestoreIsShownAsFirebase() {
        let account = VaultAccount(backend: "firestore", migrationState: "none")
        XCTAssertEqual(JournalStorageLocation(account: account), .firebase)
    }

    func testVaultAccountOnArgoStorage() {
        let account = VaultAccount(backend: "vault", migrationState: "switched", storageKind: "argo_s3")
        XCTAssertEqual(JournalStorageLocation(account: account), .argo)
    }

    func testVaultAccountOnItsOwnStorage() {
        let account = VaultAccount(backend: "vault", migrationState: "switched", storageKind: "user_s3")
        XCTAssertEqual(JournalStorageLocation(account: account), .own)
    }

    func testEveryLocationHasItsOwnTitle() {
        let titles = [JournalStorageLocation.argo, .own, .firebase].map(\.title)
        XCTAssertEqual(Set(titles).count, 3)
    }
}
