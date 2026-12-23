import AppKit
import UserNotifications

/// Native macOS application delegate: wires Notification Center taps (Mirror
/// Echo deep-linking), schedules periodic encouragement refreshes via
/// `NSBackgroundActivityScheduler`, and forwards background URLSession events.
final class MacAppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {

    var onBackgroundURLSessionEvents: ((@escaping () -> Void) -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self

        EncouragementRefreshTask.register {
            await MainActor.run {
                NotificationCenter.default.post(name: .encouragementRefreshRequested, object: nil)
            }
            try? await Task.sleep(for: EncouragementRefreshTask.handlerBudget)
        }
        EncouragementRefreshTask.schedule()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// A tapped Mirror Echo notification opens its detail view.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let id = MirrorRouter.mirrorId(from: response.notification.request.content.userInfo)
        Task { @MainActor in
            MirrorRouter.shared.open(mirrorId: id)
            NSApp.activate(ignoringOtherApps: true)
            completionHandler()
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }
}

extension Notification.Name {
    static let encouragementRefreshRequested = Notification.Name("ll-encouragement-refresh-requested")
    static let macNewEntryRequested = Notification.Name("argo-mac-new-entry-requested")
    static let macSelectTabRequested = Notification.Name("argo-mac-select-tab-requested")
    static let macFocusSearchRequested = Notification.Name("argo-mac-focus-search-requested")
}
