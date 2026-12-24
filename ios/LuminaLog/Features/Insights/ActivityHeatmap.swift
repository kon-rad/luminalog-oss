import SwiftUI

/// GitHub-style calendar heatmap. Columns are weeks; rows are weekdays
/// (Sun…Sat). Cell intensity scales with entries written that day.
struct ActivityHeatmap: View {
    let days: [ActivityDay]
    var calendar: Calendar = .current

    /// Group days into week columns keyed by weekday (1...7).
    private var weeks: [[ActivityDay?]] {
        guard let first = days.first else { return [] }
        var columns: [[ActivityDay?]] = []
        var current = [ActivityDay?](repeating: nil, count: 7)
        let firstWeekday = calendar.component(.weekday, from: first.date) // 1=Sun
        // Pad the leading offset so week one aligns to the weekday rows.
        var slot = firstWeekday - 1
        for day in days {
            if slot > 6 { columns.append(current); current = [ActivityDay?](repeating: nil, count: 7); slot = 0 }
            current[slot] = day
            slot += 1
        }
        columns.append(current)
        return columns
    }

    private var maxCount: Int { max(days.map(\.entryCount).max() ?? 0, 1) }

    private func color(_ day: ActivityDay?) -> Color {
        guard let day, day.entryCount > 0 else { return Color.line }
        let t = Double(day.entryCount) / Double(maxCount)
        // Ramp: 25, 60 and 100 percent accent mixed into the card colour.
        let amount = t < 0.34 ? 0.25 : (t < 0.67 ? 0.6 : 1.0)
        return Self.mix(Color.accentWarm, into: Color.cardBackground, amount: amount)
    }

    private static func mix(_ a: Color, into b: Color, amount: Double) -> Color {
        var ar: CGFloat = 0, ag: CGFloat = 0, ab: CGFloat = 0, aa: CGFloat = 0
        var br: CGFloat = 0, bg: CGFloat = 0, bb: CGFloat = 0, ba: CGFloat = 0
        #if canImport(UIKit)
        UIColor(a).getRed(&ar, green: &ag, blue: &ab, alpha: &aa)
        UIColor(b).getRed(&br, green: &bg, blue: &bb, alpha: &ba)
        #elseif canImport(AppKit)
        (NSColor(a).usingColorSpace(.sRGB) ?? .clear).getRed(&ar, green: &ag, blue: &ab, alpha: &aa)
        (NSColor(b).usingColorSpace(.sRGB) ?? .clear).getRed(&br, green: &bg, blue: &bb, alpha: &ba)
        #endif
        let k = CGFloat(amount)
        return Color(red: Double(br + (ar - br) * k), green: Double(bg + (ag - bg) * k), blue: Double(bb + (ab - bb) * k))
    }

    private var totalEntries: Int { days.reduce(0) { $0 + $1.entryCount } }
    private var activeDays: Int { days.filter { $0.entryCount > 0 }.count }

    private var yearLabel: String {
        guard let first = days.first?.date, let last = days.last?.date else { return "" }
        let y1 = calendar.component(.year, from: first)
        let y2 = calendar.component(.year, from: last)
        return y1 == y2 ? "\(y1)" : "\(y1) – \(y2)"
    }

    private func monthLabel(for weekIndex: Int) -> String? {
        guard let firstDay = weeks[weekIndex].compactMap({ $0 }).first?.date else { return nil }
        let month = calendar.component(.month, from: firstDay)
        if weekIndex > 0,
           let prevDay = weeks[weekIndex - 1].compactMap({ $0 }).first?.date,
           calendar.component(.month, from: prevDay) == month {
            return nil
        }
        return firstDay.formatted(.dateTime.month(.abbreviated))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            if !yearLabel.isEmpty {
                Text(yearLabel)
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 3) {
                    ForEach(Array(weeks.enumerated()), id: \.offset) { weekIndex, week in
                        VStack(alignment: .leading, spacing: 4) {
                            VStack(spacing: 3) {
                                ForEach(0..<7, id: \.self) { row in
                                    RoundedRectangle(cornerRadius: CornerRadius.small / 2)
                                        .fill(color(week[row]))
                                        .frame(width: 12, height: 12)
                                }
                            }
                            Text(monthLabel(for: weekIndex) ?? " ")
                                .font(.system(size: 10))
                                .foregroundStyle(Color.textSecondary)
                                .fixedSize(horizontal: true, vertical: false)
                                .frame(width: 12, alignment: .leading)
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Journaling activity calendar")
        .accessibilityValue(Text("\(totalEntries) entries across \(activeDays) active days"))
    }
}

#Preview {
    let cal = Calendar.current
    let today = cal.startOfDay(for: Date())
    let days = (0..<70).reversed().map { offset -> ActivityDay in
        let d = cal.date(byAdding: .day, value: -offset, to: today)!
        return ActivityDay(date: d, entryCount: offset % 4, wordCount: offset * 10)
    }
    return ActivityHeatmap(days: days).padding()
}
