import SwiftUI

// StoreKitTest requires an app identity. Keep live billing SDKs out of this process.
@main
struct JournalStoreKitHost: App {
    var body: some Scene {
        WindowGroup { Text("Journal StoreKit tests") }
    }
}
