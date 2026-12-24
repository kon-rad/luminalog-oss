import SwiftUI

#if os(macOS)

// MARK: - Navigation bar display mode shim

enum MacNavigationBarTitleDisplayMode {
    case automatic
    case inline
    case large
}

extension View {
    func navigationBarTitleDisplayMode(_ displayMode: MacNavigationBarTitleDisplayMode) -> some View {
        self
    }
}

// MARK: - Toolbar placement shims

extension ToolbarItemPlacement {
    static var topBarLeading: ToolbarItemPlacement { .cancellationAction }
    static var topBarTrailing: ToolbarItemPlacement { .confirmationAction }
    static var bottomBar: ToolbarItemPlacement { .automatic }
    static var navigationBarLeading: ToolbarItemPlacement { .cancellationAction }
    static var navigationBarTrailing: ToolbarItemPlacement { .confirmationAction }
}

// MARK: - Text input & keyboard shims

enum MacTextInputAutocapitalization {
    case never
    case words
    case sentences
    case characters
}

enum MacKeyboardType {
    case `default`
    case emailAddress
    case URL
    case numberPad
    case phonePad
    case decimalPad
    case asciiCapable
}

enum MacLegacyAutocapitalization {
    case none
    case words
    case sentences
    case allCharacters
}

extension View {
    func textInputAutocapitalization(_ autocapitalization: MacTextInputAutocapitalization?) -> some View {
        self
    }

    func autocapitalization(_ style: MacLegacyAutocapitalization) -> some View {
        self
    }

    func keyboardType(_ type: MacKeyboardType) -> some View {
        self
    }

    func statusBarHidden(_ hidden: Bool = true) -> some View {
        self
    }
}

// MARK: - Full-screen cover -> desktop sheet shim

extension View {
    func fullScreenCover<Item: Identifiable, Content: View>(
        item: Binding<Item?>,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        sheet(item: item, onDismiss: onDismiss) { value in
            content(value)
                .frame(minWidth: 720, idealWidth: 860, minHeight: 560, idealHeight: 680)
        }
    }

    func fullScreenCover<Content: View>(
        isPresented: Binding<Bool>,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        sheet(isPresented: isPresented, onDismiss: onDismiss) {
            content()
                .frame(minWidth: 720, idealWidth: 860, minHeight: 560, idealHeight: 680)
        }
    }
}

#endif
