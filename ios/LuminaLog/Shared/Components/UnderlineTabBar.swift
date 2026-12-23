import SwiftUI

/// Horizontal underline tab strip: the style used by Settings > Memory, shared so the chat and
/// call detail pages match it. The selected tab is semibold in the accent colour with a 2.5 pt
/// underline that slides between tabs; a hairline divider closes the strip.
struct UnderlineTabBar<Value: Hashable>: View {
    let options: [Value]
    @Binding var selection: Value
    let title: (Value) -> String
    /// Distinguishes the sliding underline when two strips can be on screen together.
    var underlineID: String = "underlineTab"
    @Namespace private var underlineNamespace
    @ScaledMetric(relativeTo: .subheadline) private var stripHeight: CGFloat = 42

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Spacing.m) {
                        ForEach(options, id: \.self) { option in
                            tabButton(option)
                                .id(option)
                        }
                    }
                    .padding(.horizontal, Spacing.screenMargin)
                }
                // A horizontal ScrollView is vertically greedy and fixedSize did not
                // constrain it on device (a ~120pt empty band showed above the list),
                // so the strip gets an explicit, Dynamic Type scaled height.
                .frame(height: stripHeight)
                .onChange(of: selection) { _, newValue in
                    withAnimation(.easeInOut(duration: 0.2)) {
                        proxy.scrollTo(newValue, anchor: .center)
                    }
                }
            }
            Divider()
                .overlay(Color.line)
        }
        .background(Color.appBackground)
    }

    private func tabButton(_ option: Value) -> some View {
        let isSelected = selection == option
        let label = title(option)
        return Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                selection = option
            }
        } label: {
            VStack(spacing: Spacing.xs) {
                Text(label)
                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.accentText : Color.textSecondary)
                    .lineLimit(1)
                ZStack {
                    Color.clear.frame(height: 2.5)
                    if isSelected {
                        Rectangle()
                            .fill(Color.accentWarm)
                            .frame(height: 2.5)
                            .matchedGeometryEffect(id: underlineID, in: underlineNamespace)
                    }
                }
            }
            .padding(.top, Spacing.s)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(label) tab")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}
