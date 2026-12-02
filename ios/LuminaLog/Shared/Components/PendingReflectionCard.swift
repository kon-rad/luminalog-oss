import SwiftUI

/// A report that still needs generation. Opening it retries the stored date.
struct PendingReflectionCard: View {
    let date: String
    var badge: String? = nil

    private var displayDate: String {
        let parser = DateFormatter()
        parser.dateFormat = "yyyy-MM-dd"
        guard let day = parser.date(from: date) else { return date }
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d"
        return formatter.string(from: day)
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
                .frame(maxWidth: .infinity, maxHeight: .infinity)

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
                Text("Daily Reflection")
                    .font(.uiBody.weight(.semibold))
                    .foregroundStyle(Color.onGold)
                    .lineLimit(2)
                Spacer(minLength: Spacing.xs)
                Text("Tap to view")
                    .font(.captionText)
                    .foregroundStyle(Color.onGold.opacity(0.7))
            }
            .padding(Spacing.s)
        }
        .frame(width: 120, height: 150)
        .clipShape(RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous))
    }
}
