import Foundation
import SwiftUI
import ImageIO
import UniformTypeIdentifiers

#if canImport(UIKit)
import UIKit
public typealias PlatformImage = UIImage
public typealias PlatformColor = UIColor
#elseif canImport(AppKit)
import AppKit
import IOKit.pwr_mgt
public typealias PlatformImage = NSImage
public typealias PlatformColor = NSColor
#endif

// MARK: - Image helpers

extension Image {
    init(platformImage: PlatformImage) {
        #if canImport(UIKit)
        self.init(uiImage: platformImage)
        #elseif canImport(AppKit)
        self.init(nsImage: platformImage)
        #endif
    }
}

extension PlatformImage {
    static func from(cgImage: CGImage) -> PlatformImage {
        #if canImport(UIKit)
        UIImage(cgImage: cgImage)
        #elseif canImport(AppKit)
        NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        #endif
    }

    static func from(contentsOfFile path: String) -> PlatformImage? {
        #if canImport(UIKit)
        UIImage(contentsOfFile: path)
        #elseif canImport(AppKit)
        NSImage(contentsOfFile: path)
        #endif
    }

    var platformCGImage: CGImage? {
        #if canImport(UIKit)
        return self.cgImage
        #elseif canImport(AppKit)
        var rect = CGRect(origin: .zero, size: self.size)
        return self.cgImage(forProposedRect: &rect, context: nil, hints: nil)
        #endif
    }

    func platformJPEGData(compressionQuality: CGFloat) -> Data? {
        #if canImport(UIKit)
        return self.jpegData(compressionQuality: compressionQuality)
        #elseif canImport(AppKit)
        guard let cg = self.platformCGImage else { return nil }
        let rep = NSBitmapImageRep(cgImage: cg)
        return rep.representation(using: .jpeg, properties: [.compressionFactor: compressionQuality])
        #endif
    }

    func platformPNGData() -> Data? {
        #if canImport(UIKit)
        return self.pngData()
        #elseif canImport(AppKit)
        guard let cg = self.platformCGImage else { return nil }
        let rep = NSBitmapImageRep(cgImage: cg)
        return rep.representation(using: .png, properties: [:])
        #endif
    }

    func platformResized(to targetSize: CGSize) -> PlatformImage {
        #if canImport(UIKit)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: targetSize, format: format).image { _ in
            self.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        #elseif canImport(AppKit)
        let result = NSImage(size: targetSize)
        result.lockFocus()
        defer { result.unlockFocus() }
        NSGraphicsContext.current?.imageInterpolation = .high
        self.draw(
            in: NSRect(origin: .zero, size: targetSize),
            from: NSRect(origin: .zero, size: self.size),
            operation: .copy,
            fraction: 1.0
        )
        return result
        #endif
    }
}

#if canImport(AppKit) && !canImport(UIKit)
extension NSImage {
    func jpegData(compressionQuality: CGFloat) -> Data? {
        platformJPEGData(compressionQuality: compressionQuality)
    }

    func pngData() -> Data? {
        platformPNGData()
    }
}
#endif

// MARK: - Pasteboard & Haptics

enum PlatformPasteboard {
    static func readString() -> String? {
        #if canImport(UIKit)
        UIPasteboard.general.string
        #elseif canImport(AppKit)
        NSPasteboard.general.string(forType: .string)
        #endif
    }

    static func copy(_ string: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = string
        #elseif canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        #endif
    }

    static func copy(_ image: PlatformImage) {
        #if canImport(UIKit)
        UIPasteboard.general.image = image
        #elseif canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
        #endif
    }
}

enum PlatformHaptics {
    @MainActor
    static func notifySuccess() {
        #if canImport(UIKit)
        let generator = UINotificationFeedbackGenerator()
        generator.notificationOccurred(.success)
        #endif
    }
}

// MARK: - System & Application helpers

@MainActor
enum PlatformApplication {
    #if canImport(AppKit) && !canImport(UIKit)
    private static var sleepAssertionID: IOPMAssertionID = 0
    private static var hasSleepAssertion = false
    #endif

    static func openURL(_ url: URL) {
        #if canImport(UIKit)
        UIApplication.shared.open(url)
        #elseif canImport(AppKit)
        NSWorkspace.shared.open(url)
        #endif
    }

    static func canOpenURL(_ url: URL) -> Bool {
        #if canImport(UIKit)
        return UIApplication.shared.canOpenURL(url)
        #elseif canImport(AppKit)
        return NSWorkspace.shared.urlForApplication(toOpen: url) != nil
        #endif
    }

    static func openPrivacySettings(pane: String = "Privacy") {
        #if canImport(UIKit)
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
        #elseif canImport(AppKit)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
        #endif
    }

    static func setIdleTimerDisabled(_ disabled: Bool) {
        #if canImport(UIKit)
        UIApplication.shared.isIdleTimerDisabled = disabled
        #elseif canImport(AppKit)
        if disabled {
            guard !hasSleepAssertion else { return }
            let status = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Argo active voice recording or live call" as CFString,
                &sleepAssertionID
            )
            hasSleepAssertion = (status == kIOReturnSuccess)
        } else if hasSleepAssertion {
            IOPMAssertionRelease(sleepAssertionID)
            sleepAssertionID = 0
            hasSleepAssertion = false
        }
        #endif
    }

    nonisolated static var didBecomeActiveNotification: Notification.Name {
        #if canImport(UIKit)
        UIApplication.didBecomeActiveNotification
        #elseif canImport(AppKit)
        NSApplication.didBecomeActiveNotification
        #endif
    }

    nonisolated static var isSystemDarkMode: Bool {
        #if canImport(UIKit)
        if Thread.isMainThread {
            return MainActor.assumeIsolated { UIScreen.main.traitCollection.userInterfaceStyle == .dark }
        }
        return false
        #elseif canImport(AppKit)
        if Thread.isMainThread {
            return MainActor.assumeIsolated {
                NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            }
        }
        return UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
        #endif
    }

    static var deviceIdentifier: String {
        #if canImport(UIKit)
        return UIDevice.current.identifierForVendor?.uuidString ?? "local-device"
        #elseif canImport(AppKit)
        let key = "argo.mac.deviceIdentifier"
        if let existing = UserDefaults.standard.string(forKey: key), !existing.isEmpty {
            return existing
        }
        let fresh = UUID().uuidString
        UserDefaults.standard.set(fresh, forKey: key)
        return fresh
        #endif
    }
}

// MARK: - SwiftUI Cross-Platform Modifiers

extension ToolbarItemPlacement {
    static var platformLeading: ToolbarItemPlacement {
        #if os(iOS)
        .topBarLeading
        #else
        .cancellationAction
        #endif
    }

    static var platformTrailing: ToolbarItemPlacement {
        #if os(iOS)
        .topBarTrailing
        #else
        .confirmationAction
        #endif
    }

    static var platformBottom: ToolbarItemPlacement {
        #if os(iOS)
        .bottomBar
        #else
        .automatic
        #endif
    }
}

enum PlatformAutocapitalization {
    case never
    case words
    case sentences
}

enum PlatformKeyboardKind {
    case emailAddress
    case URL
    case numberPad
}

extension View {
    @ViewBuilder
    func platformInlineNavigationTitle() -> some View {
        #if os(iOS)
        self.navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }

    @ViewBuilder
    func platformLargeNavigationTitle() -> some View {
        #if os(iOS)
        self.navigationBarTitleDisplayMode(.large)
        #else
        self
        #endif
    }

    @ViewBuilder
    func platformAutocapitalization(_ style: PlatformAutocapitalization) -> some View {
        #if os(iOS)
        switch style {
        case .never: self.textInputAutocapitalization(.never)
        case .words: self.textInputAutocapitalization(.words)
        case .sentences: self.textInputAutocapitalization(.sentences)
        }
        #else
        self
        #endif
    }

    @ViewBuilder
    func platformKeyboardType(_ kind: PlatformKeyboardKind) -> some View {
        #if os(iOS)
        switch kind {
        case .emailAddress: self.keyboardType(.emailAddress)
        case .URL: self.keyboardType(.URL)
        case .numberPad: self.keyboardType(.numberPad)
        }
        #else
        self
        #endif
    }

    @ViewBuilder
    func platformFullScreenModal<Item: Identifiable, Content: View>(
        item: Binding<Item?>,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        #if os(iOS)
        self.fullScreenCover(item: item, onDismiss: onDismiss, content: content)
        #else
        self.sheet(item: item, onDismiss: onDismiss) { value in
            content(value)
                .frame(minWidth: 720, idealWidth: 860, minHeight: 560, idealHeight: 680)
        }
        #endif
    }

    @ViewBuilder
    func platformFullScreenModal<Content: View>(
        isPresented: Binding<Bool>,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        #if os(iOS)
        self.fullScreenCover(isPresented: isPresented, onDismiss: onDismiss, content: content)
        #else
        self.sheet(isPresented: isPresented, onDismiss: onDismiss) {
            content()
                .frame(minWidth: 720, idealWidth: 860, minHeight: 560, idealHeight: 680)
        }
        #endif
    }

    @MainActor
    func renderAsPlatformImage(scale: CGFloat = 3.0) -> PlatformImage {
        let renderer = ImageRenderer(content: self)
        renderer.scale = scale
        #if canImport(UIKit)
        return renderer.uiImage ?? UIImage()
        #elseif canImport(AppKit)
        return renderer.nsImage ?? NSImage()
        #endif
    }
}

// MARK: - Platform Share Sheet (Files & Images)

#if canImport(UIKit)
struct PlatformActivitySheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#elseif canImport(AppKit)
struct PlatformActivitySheet: View {
    let items: [Any]
    @Environment(\.dismiss) private var dismiss
    @State private var statusMessage: String?

    var body: some View {
        VStack(spacing: 16) {
            Text("Share or Save")
                .font(.headline)

            if let statusMessage {
                Text(statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 12) {
                Button("Save to Disk…") {
                    saveFirstItem()
                }
                .buttonStyle(.borderedProminent)

                Button("Copy") {
                    copyFirstItem()
                }
                .buttonStyle(.bordered)

                MacSharingPickerButton(items: items)
                    .frame(width: 110, height: 28)

                Button("Done") { dismiss() }
                    .buttonStyle(.bordered)
            }
        }
        .padding(24)
        .frame(minWidth: 420)
    }

    private func copyFirstItem() {
        if let image = items.first(where: { $0 is NSImage }) as? NSImage {
            PlatformPasteboard.copy(image)
            statusMessage = "Copied image to clipboard."
        } else if let text = items.first(where: { $0 is String }) as? String {
            PlatformPasteboard.copy(text)
            statusMessage = "Copied to clipboard."
        } else if let url = items.first(where: { $0 is URL }) as? URL {
            PlatformPasteboard.copy(url.path)
            statusMessage = "Copied file path."
        }
    }

    private func saveFirstItem() {
        let panel = NSSavePanel()
        if let url = items.first(where: { $0 is URL }) as? URL {
            panel.nameFieldStringValue = url.lastPathComponent
            if panel.runModal() == .OK, let dest = panel.url {
                try? FileManager.default.removeItem(at: dest)
                do {
                    try FileManager.default.copyItem(at: url, to: dest)
                    statusMessage = "Saved to \(dest.lastPathComponent)."
                } catch {
                    statusMessage = "Could not save file: \(error.localizedDescription)"
                }
            }
        } else if let image = items.first(where: { $0 is NSImage }) as? NSImage {
            panel.allowedContentTypes = [.png]
            panel.nameFieldStringValue = "Argo-Card.png"
            if panel.runModal() == .OK, let dest = panel.url, let data = image.platformPNGData() {
                do {
                    try data.write(to: dest, options: .atomic)
                    statusMessage = "Saved to \(dest.lastPathComponent)."
                } catch {
                    statusMessage = "Could not save image: \(error.localizedDescription)"
                }
            }
        }
    }
}

struct MacSharingPickerButton: NSViewRepresentable {
    let items: [Any]

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: "Share…", target: context.coordinator, action: #selector(Coordinator.showPicker(_:)))
        button.bezelStyle = .rounded
        return button
    }

    func updateNSView(_ nsView: NSButton, context: Context) {
        context.coordinator.items = items
    }

    func makeCoordinator() -> Coordinator { Coordinator(items: items) }

    final class Coordinator: NSObject {
        var items: [Any]
        init(items: [Any]) { self.items = items }

        @objc func showPicker(_ sender: NSButton) {
            let picker = NSSharingServicePicker(items: items)
            picker.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        }
    }
}
#endif
