import XCTest
@testable import LuminaLog

final class DailyWordsTests: XCTestCase {

    private let tz = TimeZone(identifier: "America/Los_Angeles")!

    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = tz
        return c
    }

    private func date(_ y: Int, _ m: Int, _ d: Int, hour: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: hour))!
    }

    private func reconcile(
        _ current: UserProfile.Stats,
        todayTotal: Int,
        now: Date
    ) -> UserProfile.Stats {
        DailyWords.reconciled(
            current: current,
            todayTotal: todayTotal,
            now: now,
            timezone: tz
        )
    }

    func testUnchangedWordsKeepStatsStableWithinTheSameDay() {
        let initial = reconcile(UserProfile.Stats(streakCount: 0, lastEntryDate: nil, totalWords: 0), todayTotal: 100, now: date(2026, 6, 10, hour: 9))
        let repeated = reconcile(initial, todayTotal: 100, now: date(2026, 6, 10, hour: 12))
        XCTAssertEqual(repeated, initial)
        let nextDay = reconcile(initial, todayTotal: 100, now: date(2026, 6, 11))
        XCTAssertNotEqual(nextDay.goalDayDate, initial.goalDayDate)
    }
}
