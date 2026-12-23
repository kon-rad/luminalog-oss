import SwiftUI

/// Native macOS menu bar commands and keyboard shortcuts for Argo.
struct MacCommands: Commands {

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Journal Entry") {
                NotificationCenter.default.post(name: .macNewEntryRequested, object: nil)
            }
            .keyboardShortcut("n", modifiers: .command)
        }

        CommandMenu("Navigate") {
            Button("Home") {
                NotificationCenter.default.post(name: .macSelectTabRequested, object: AppTab.home)
            }
            .keyboardShortcut("1", modifiers: .command)

            Button("Journal") {
                NotificationCenter.default.post(name: .macSelectTabRequested, object: AppTab.journal)
            }
            .keyboardShortcut("2", modifiers: .command)

            Button("Chats & Voice") {
                NotificationCenter.default.post(name: .macSelectTabRequested, object: AppTab.chats)
            }
            .keyboardShortcut("3", modifiers: .command)

            Button("Menu & Settings") {
                NotificationCenter.default.post(name: .macSelectTabRequested, object: AppTab.settings)
            }
            .keyboardShortcut("4", modifiers: .command)

            Divider()

            Button("Search Journal") {
                NotificationCenter.default.post(name: .macFocusSearchRequested, object: nil)
            }
            .keyboardShortcut("f", modifiers: .command)
        }
    }
}
