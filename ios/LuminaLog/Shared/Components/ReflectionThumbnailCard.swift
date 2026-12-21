import SwiftUI

/// 120×150 pt thumbnail card shown in the Daily Reflections carousel.
struct ReflectionThumbnailCard: View {
    let report: DailyInsightsReport
    var badge: String? = nil

    private var displayDate: String {
        let parser = DateFormatter()
        parser.dateFormat = "yyyy-MM-dd"
        guard let date = parser.date(from: report.date) else { return report.date }
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d"
        return formatter.string(from: date)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.goldSurface

            Image("CrosshatchInk")
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 84, height: 84)
                .foregroundStyle(Color.onGold.opacity(0.4))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)

            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                    Text(displayDate)
                        .font(.captionText.weight(.semibold))
                        .foregroundStyle(Color.onGold)
                    if let badge {
                        Text(badge)
                            .font(.system(size: 7, weight: .bold))
                            .foregroundStyle(Color.onGold)
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous).fill(Color.onGold.opacity(0.25)))
                    }
                }

                Spacer(minLength: Spacing.s)

                if DevFlags.emotionDetection, let top = report.emotions.first {
                    Text(top.name)
                        .font(.uiBody.weight(.semibold))
                        .foregroundStyle(Color.onGold)
                        .lineLimit(1)
                    GeometryReader { geo in
                        RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous)
                            .fill(Color.onGold.opacity(0.15))
                            .overlay(alignment: .leading) {
                                RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous)
                                    .fill(Color.onGold)
                                    .frame(width: geo.size.width * min(1, max(0, CGFloat(top.score))))
                            }
                    }
                    .frame(height: 3)
                    .padding(.top, 3)
                }

                Spacer(minLength: Spacing.xs)

                HStack(spacing: 6) {
                    Text("\(report.totalWords.formatted()) words")
                    HStack(spacing: 2) {
                        Image(systemName: "flame").accessibilityHidden(true)
                        Text("\(report.streakCount)")
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(report.streakCount) day streak")
                }
                .font(.captionText)
                .foregroundStyle(Color.onGold.opacity(0.7))
                .lineLimit(1)
            }
            .padding(Spacing.s)
        }
        .frame(width: 120, height: 150)
        .clipShape(RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous))
    }
}

#Preview {
    ReflectionThumbnailCard(report: .init(
        date: "2026-06-22",
        findings: "", gem: "", emotionSummary: "",
        totalWords: 847, streakCount: 14,
        emotions: [.init(name: "Calm", score: 0.72)]
    ))
    .padding()
    .background(Color.appBackground)
}
