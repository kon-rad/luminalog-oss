import SwiftUI

/// Horizontal section navigation, shared by Memory and conversation screens.
struct UnderlineTabs<Option: Hashable>: View {
    let options: [Option]
    @Binding var selection: Option
    let title: (Option) -> String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var animation: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.2) }
    @Namespace private var underlineNamespace
    @ScaledMetric(relativeTo: .subheadline) private var stripHeight: CGFloat = 44

    var body: some View {
        VStack(spacing: 0) {
            // A short strip needs no scroll offset. In particular, a call can
            // change header height while the transcript is being presented.
            ViewThatFits(in: .horizontal) {
                tabRow.fixedSize(horizontal: true, vertical: false)
                scrollingRow
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: max(44, stripHeight))
            .clipped()
            Divider()
                .overlay(Color.line)
        }
        .background(Color.appBackground)
    }

    private var tabRow: some View {
        HStack(spacing: Spacing.m) {
            ForEach(options, id: \.self) { tab in
                tabButton(tab)
            }
        }
        .padding(.horizontal, Spacing.screenMargin)
    }

    private var scrollingRow: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                tabRow
            }
            .onAppear { proxy.scrollTo(selection, anchor: .center) }
            .onChange(of: selection) { _, value in
                withAnimation(animation) { proxy.scrollTo(value, anchor: .center) }
            }
        }
    }

    private func tabButton(_ tab: Option) -> some View {
        let isSelected = selection == tab
        return Button {
            withAnimation(animation) {
                selection = tab
            }
        } label: {
            VStack(spacing: Spacing.xs) {
                Text(title(tab))
                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.accentText : Color.textSecondary)
                    .lineLimit(1)
                ZStack {
                    Color.clear.frame(height: 2.5)
                    if isSelected {
                        Rectangle()
                            .fill(Color.accentWarm)
                            .frame(height: 2.5)
                            .matchedGeometryEffect(id: "selection", in: underlineNamespace)
                    }
                }
            }
            .padding(.top, Spacing.s)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title(tab)) tab")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}
