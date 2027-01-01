import XCTest
import SwiftUI
@testable import LuminaLog

@MainActor
final class ArtFeedTests: XCTestCase {
    private func history(_ count: Int) -> MockDailyReportRepository {
        let store = MockDailyReportRepository()
        store.storedHistory = (0..<count).map { i in
            DailyInsightsReport(id: "day_\(i)", date: "2026-12-31", findings: "",
                gem: "Quiet light\nOver the hill\nMorning", emotionSummary: "",
                totalWords: 30, streakCount: 1, emotions: [],
                imageUrl: URL(string: "https://example.invalid/\(i)"))
        }
        return store
    }

    func testArtLivesOutsideBottomNavigation() {
        XCTAssertEqual(AppTab.allCases, [.home, .journal, .chats, .settings])
    }

    func testPagesPastSameDayReportsAndStopsAtEnd() async {
        let store = history(29)
        let feed = ArtFeed()
        for count in [12, 24, 29, 29] {
            await feed.loadMore(from: store)
            XCTAssertEqual(feed.reports.count, count)
        }
        XCTAssertEqual(feed.reports, store.storedHistory)
        XCTAssertTrue(feed.exhausted)
    }

    func testEmptyHistory() async {
        let feed = ArtFeed()
        await feed.loadMore(from: history(0))
        XCTAssertTrue(feed.exhausted)
        XCTAssertFalse(feed.failed)
    }

    func testPreparesAheadAndEvictsOldImages() async {
        let store = history(16)
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { _ in }
        let feed = ArtFeed { _ in photo }
        await feed.loadMore(from: store)
        for index in [0, 7, 8] {
            feed.prepare(at: index)
            let expected = Set((max(0, index - 1)...(index + 3)).map { "day_\($0)" })
            for _ in 0..<100 where Set(feed.photos.keys) != expected {
                try? await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(Set(feed.photos.keys), expected)
        }
    }

    func testShareRasterizesCardWithoutNetwork() async {
        let report = history(1).storedHistory[0]
        let card = ArtCard(report: report, photo: nil)
        let preview = card.view(insets: EdgeInsets(top: 60, leading: 0, bottom: 110, trailing: 0))
            .frame(width: 390, height: 844).renderAsUIImage()
        XCTAssertEqual(preview.cgImage?.width, 1170)
        XCTAssertEqual(preview.cgImage?.height, 2532)
        let image = card.view().renderAsUIImage()
        XCTAssertEqual(image.cgImage?.width, 960)
        XCTAssertEqual(image.cgImage?.height, 2076)
    }
}

extension ArtFeedTests {
    func testVerticalPagingRequestsSecondBatchBeforeLastCard() async throws {
        let store = history(25)
        for i in store.storedHistory.indices { store.storedHistory[i].imageUrl = nil }
        let host = UIHostingController(rootView: ArtFeedView(repository: store, onClose: {}))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        func scrollView(in view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView { return scroll }
            for child in view.subviews {
                if let result = scrollView(in: child) { return result }
            }
            return nil
        }

        try await Task.sleep(for: .seconds(1))
        let scroll = try XCTUnwrap(scrollView(in: host.view))
        let height = scroll.bounds.height - scroll.adjustedContentInset.top - scroll.adjustedContentInset.bottom
        XCTAssertEqual(height, window.bounds.height, accuracy: 1)
        XCTAssertEqual(scroll.contentSize.height, 12 * height, accuracy: 12)
        scroll.setContentOffset(CGPoint(x: 0, y: height * 8 - scroll.adjustedContentInset.top), animated: true)
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(scroll.contentSize.height, 24 * height, accuracy: 24)
    }
}
