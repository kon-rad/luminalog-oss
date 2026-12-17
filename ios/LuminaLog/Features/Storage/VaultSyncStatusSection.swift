import SwiftUI

/// The sync state of a portable-vault account, at the top of Menu > Storage.
/// Renders nothing for a Firestore account, whose Storage screen is unchanged.
struct VaultSyncStatusSection: View {

    @ObservedObject var model: VaultSyncStatusModel

    var body: some View {
        if let display = model.display {
            ThemedSection(header: "Journal storage") {
                ThemedRow {
                    HStack(alignment: .top, spacing: Spacing.s) {
                        Image(systemName: display.symbol)
                            .font(.uiBody)
                            .foregroundStyle(tint(display))
                            .frame(width: 24)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(display.title).font(.uiBody).foregroundStyle(Color.textPrimary)
                            Text(display.detail)
                                .font(.captionText)
                                .foregroundStyle(Color.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private func tint(_ display: VaultSyncDisplay) -> Color {
        switch display {
        case .synced, .saving, .waiting: return .textSecondary
        case .paused, .storageChanged, .unavailable: return .danger
        }
    }
}
