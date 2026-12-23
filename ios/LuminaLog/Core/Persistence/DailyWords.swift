import Foundation

enum DailyWords {

    static func reconciled(
        current: UserProfile.Stats,
        todayTotal: Int,
        now: Date,
        timezone: TimeZone
    ) -> UserProfile.Stats {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timezone

        var next = current

        // goalDayWords is authoritative for today's day.
        // Keep the existing day marker stable across identical recalculations.
        if current.goalDayDate.map({ calendar.isDate($0, inSameDayAs: now) }) != true {
            next.goalDayDate = now
        }
        next.goalDayWords = todayTotal

        return next
    }
}
