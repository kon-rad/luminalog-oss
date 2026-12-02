import SwiftUI

/// The six Journal Detail tabs. Map sits second, right after Main,
/// and More sits last with entry metadata and links to extracted facts and memories.
enum JournalDetailTab: String, CaseIterable, Identifiable {
    case main = "Main"
    case map = "Map"
    case insights = "Insights"
    case prompts = "Prompts"
    case related = "Related"
    case more = "More"

    var id: String { rawValue }
}

/// Underline-style segmented control for the detail tabs — selected segment
/// gets primary text and a warm accent underline that slides between tabs.
struct DetailTabBar: View {

    @Binding var selection: JournalDetailTab

    @Namespace private var underlineNamespace

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(JournalDetailTab.allCases) { tab in
                    segment(for: tab)
                }
            }

            Divider()
                .overlay(Color.textSecondary.opacity(0.2))
        }
        .background(Color.appBackground)
    }

    private func segment(for tab: JournalDetailTab) -> some View {
        let isSelected = selection == tab
        return Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                selection = tab
            }
        } label: {
            VStack(spacing: Spacing.s) {
                // Caption rather than body: five labels do not fit a 393pt screen at
                // body size, and the tab bar is chrome.
                Text(tab.rawValue)
                    .font(.captionText.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.accentText : Color.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)

                ZStack {
                    Color.clear
                        .frame(height: 3)
                    if isSelected {
                        Rectangle()
                            .fill(Color.accentWarm)
                            .frame(height: 3)
                            .matchedGeometryEffect(id: "underline", in: underlineNamespace)
                    }
                }
            }
            .padding(.top, Spacing.s)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(tab.rawValue) tab")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}

// MARK: - Previews

#Preview("Light") {
    DetailTabBarPreview()
}

#Preview("Dark") {
    DetailTabBarPreview()
        .preferredColorScheme(.dark)
}

private struct DetailTabBarPreview: View {
    @State private var selection: JournalDetailTab = .main

    var body: some View {
        ZStack {
            Color.appBackground.ignoresSafeArea()
            DetailTabBar(selection: $selection)
        }
    }
}
