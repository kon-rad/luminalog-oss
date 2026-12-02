import SwiftUI
import UIKit
import XCTest
@testable import LuminaLog

/// Regression tests for pushing into "What Argo knows" (UserFactsView) from
/// SettingsView and then into UserFactDetailView.
///
/// Mixing boolean `.navigationDestination(isPresented:)` in SettingsView with
/// value-based `NavigationLink(value: UserFactsRoute.fact(...))` inside
/// UserFactsView caused SwiftUI to keep the boolean destination pinned on top
/// of the value path, stacking a duplicate "What Argo knows" list view on top
/// of the tapped memory detail page.
@MainActor
final class UserFactsNavigationTests: XCTestCase {

    func testTappingMemoryFromSettingsPushesDetailOnTopOfList() async throws {
        DevFlags.userFacts = true
        let services = AppServices.mocks()
        let fact = UserFact(
            id: "fact-1",
            category: .person,
            subject: "Maya",
            statement: "Maya is your sister in Tokyo.",
            status: .active,
            origin: .extracted,
            userAuthored: false,
            evidence: ["demo-entry-01"],
            firstObservedAt: Date(),
            lastConfirmedAt: Date(),
            validFrom: Date(),
            validTo: nil,
            supersededBy: nil,
            proposal: nil,
            createdAt: Date(),
            updatedAt: Date(),
            model: "test",
            promptVersion: 1
        )
        try await services.userFacts.save(fact)

        let reminders = ReminderCoordinator()
        let rootView = SettingsView(
            auth: services.auth,
            profiles: services.profiles,
            subscriptions: services.subscriptions,
            credits: services.credits,
            media: services.media,
            speech: services.speech,
            reminders: reminders,
            leaderboard: services.leaderboard,
            ai: services.ai,
            soul: services.soul,
            initialRoute: .userFacts
        )
        .environmentObject(services)

        let host = UIHostingController(rootView: rootView)
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        try await Task.sleep(for: .milliseconds(900))
        let nav = try XCTUnwrap(findNavigationController(in: host))

        // Stack starts at Menu -> What Argo knows
        XCTAssertEqual(nav.viewControllers.count, 2)
        XCTAssertEqual(nav.viewControllers[0].navigationItem.title, "Menu")
        XCTAssertEqual(nav.viewControllers[1].navigationItem.title, "What Argo knows")

        // Tap the memory row (section 2, row 0; section 0 is the privacy card, section 1 is the All/Facts/Memories filter)
        let tappedFact = selectCollectionCell(in: window, indexPath: IndexPath(item: 0, section: 2))
        XCTAssertTrue(tappedFact, "Expected to find and tap the fact cell in UserFactsView")

        try await Task.sleep(for: .milliseconds(900))

        // Stack MUST be Menu -> What Argo knows -> Person (detail on top, no overlapping list)
        XCTAssertEqual(nav.viewControllers.count, 3)
        XCTAssertEqual(nav.viewControllers[0].navigationItem.title, "Menu")
        XCTAssertEqual(nav.viewControllers[1].navigationItem.title, "What Argo knows")
        XCTAssertEqual(nav.viewControllers[2].navigationItem.title, "Person")
        XCTAssertEqual(nav.topViewController?.navigationItem.title, "Person")

        // Also tap the source journal entry inside UserFactDetailView (section 2, row 0)
        if let detailView = nav.topViewController?.view {
            let tappedSource = selectCollectionCell(in: detailView, indexPath: IndexPath(item: 0, section: 2))
            XCTAssertTrue(tappedSource, "Expected to find and tap the source journal entry row")
            try await Task.sleep(for: .milliseconds(900))
            XCTAssertEqual(nav.viewControllers.count, 4)
            XCTAssertEqual(nav.viewControllers[1].navigationItem.title, "What Argo knows")
            XCTAssertEqual(nav.viewControllers[2].navigationItem.title, "Person")
        }
    }

    private func findNavigationController(in vc: UIViewController) -> UINavigationController? {
        if let nav = vc as? UINavigationController { return nav }
        for child in vc.children {
            if let found = findNavigationController(in: child) { return found }
        }
        return nil
    }

    private func selectCollectionCell(in root: UIView, indexPath: IndexPath) -> Bool {
        for view in allSubviews(of: root) {
            if let collectionView = view as? UICollectionView,
               indexPath.section < collectionView.numberOfSections,
               indexPath.item < collectionView.numberOfItems(inSection: indexPath.section) {
                collectionView.selectItem(at: indexPath, animated: false, scrollPosition: [])
                collectionView.delegate?.collectionView?(collectionView, didSelectItemAt: indexPath)
                return true
            }
        }
        return false
    }

    private func allSubviews(of root: UIView) -> [UIView] {
        var result: [UIView] = [root]
        for child in root.subviews {
            result.append(contentsOf: allSubviews(of: child))
        }
        return result
    }
}
