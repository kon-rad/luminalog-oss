import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

/// Native macOS camera capture sheet for single photo or video recording using
/// `AVCaptureSession` (supports built-in FaceTime cameras and Continuity Camera),
/// plus an option to import directly from disk via `NSOpenPanel`.
struct CameraPicker: View {

    enum Mode {
        case photo
        case video
    }

    let mode: Mode
    var onImage: (Data) -> Void = { _ in }
    var onVideo: (URL) -> Void = { _ in }

    @Environment(\.dismiss) private var dismiss
    @StateObject private var controller = MacCameraController()

    static var isCameraAvailable: Bool {
        AVCaptureDevice.default(for: .video) != nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(mode == .photo ? "Take Photo" : "Record Video")
                    .font(.sectionHeader)
                    .foregroundStyle(Color.textPrimary)
                Spacer()
                Button("Choose File…") { pickFileFromDisk() }
                    .buttonStyle(.bordered)
                Button("Cancel") {
                    controller.stop()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(Spacing.m)
            .background(Color.appBackground)

            Divider()

            ZStack {
                Color.plate
                if let error = controller.errorMessage {
                    VStack(spacing: Spacing.s) {
                        Image(systemName: "video.slash")
                            .font(.largeTitle)
                            .foregroundStyle(.white.opacity(0.75))
                        Text(error)
                            .font(.uiBody)
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, Spacing.l)
                        Button("Open System Settings") {
                            PlatformApplication.openPrivacySettings(pane: "Privacy_Camera")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else {
                    MacCameraPreview(session: controller.session)
                }
            }
            .frame(minWidth: 640, minHeight: 420)

            Divider()

            HStack(spacing: Spacing.m) {
                Spacer()
                if mode == .photo {
                    Button {
                        controller.capturePhoto { data in
                            if let data {
                                onImage(data)
                                dismiss()
                            }
                        }
                    } label: {
                        Label("Capture Photo", systemImage: "camera.fill")
                            .font(.uiBody.weight(.semibold))
                            .padding(.horizontal, Spacing.m)
                            .padding(.vertical, Spacing.s)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color.accentWarm)
                    .disabled(!controller.isRunning)
                } else {
                    Button {
                        if controller.isRecording {
                            controller.stopVideoRecording { url in
                                if let url {
                                    onVideo(url)
                                    dismiss()
                                }
                            }
                        } else {
                            controller.startVideoRecording()
                        }
                    } label: {
                        Label(
                            controller.isRecording ? "Stop Recording" : "Start Recording",
                            systemImage: controller.isRecording ? "stop.circle.fill" : "record.circle"
                        )
                        .font(.uiBody.weight(.semibold))
                        .padding(.horizontal, Spacing.m)
                        .padding(.vertical, Spacing.s)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(controller.isRecording ? Color.record : Color.accentWarm)
                    .disabled(!controller.isRunning)
                }
                Spacer()
            }
            .padding(Spacing.m)
            .background(Color.appBackground)
        }
        .task { await controller.start(forVideo: mode == .video) }
        .onDisappear { controller.stop() }
    }

    private func pickFileFromDisk() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = mode == .photo ? [.image] : [.movie, .mpeg4Movie, .quickTimeMovie]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if mode == .photo {
            if let data = try? Data(contentsOf: url) {
                onImage(data)
                dismiss()
            }
        } else {
            let ext = url.pathExtension.isEmpty ? "mov" : url.pathExtension
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(UUID().uuidString).\(ext)")
            try? FileManager.default.removeItem(at: dest)
            if (try? FileManager.default.copyItem(at: url, to: dest)) != nil {
                onVideo(dest)
                dismiss()
            }
        }
    }
}

/// Multi-shot photo capture sheet matching iOS `MultiPhotoCameraView`, with
/// live camera capture plus multi-file import from disk (`NSOpenPanel`).
struct MultiPhotoCameraView: View {
    let remainingSlots: Int
    var onComplete: ([Data]) -> Void

    @StateObject private var controller = MacCameraController()
    @State private var captured: [Data] = []

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Capture Photos (\(captured.count)/\(remainingSlots))")
                    .font(.sectionHeader)
                    .foregroundStyle(Color.textPrimary)
                Spacer()
                Button("Import Files…") { importImagesFromDisk() }
                    .buttonStyle(.bordered)
                    .disabled(captured.count >= remainingSlots)
                Button("Cancel") {
                    controller.stop()
                    onComplete([])
                }
                .keyboardShortcut(.cancelAction)
                Button("Done") {
                    controller.stop()
                    onComplete(captured)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color.accentWarm)
                .disabled(captured.isEmpty)
            }
            .padding(Spacing.m)
            .background(Color.appBackground)

            Divider()

            ZStack {
                Color.plate
                if let error = controller.errorMessage {
                    VStack(spacing: Spacing.s) {
                        Image(systemName: "camera.fill")
                            .font(.largeTitle)
                            .foregroundStyle(.white.opacity(0.75))
                        Text(error)
                            .font(.uiBody)
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, Spacing.l)
                        Button("Open System Settings") {
                            PlatformApplication.openPrivacySettings(pane: "Privacy_Camera")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else {
                    MacCameraPreview(session: controller.session)
                }
            }
            .frame(minWidth: 640, minHeight: 380)

            if !captured.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Spacing.s) {
                        ForEach(Array(captured.enumerated()), id: \.offset) { index, data in
                            ZStack(alignment: .topTrailing) {
                                if let image = NSImage(data: data) {
                                    Image(nsImage: image)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: 64, height: 64)
                                        .clipShape(RoundedRectangle(cornerRadius: CornerRadius.small))
                                }
                                Button {
                                    captured.remove(at: index)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.white)
                                        .background(Circle().fill(.black.opacity(0.6)))
                                }
                                .buttonStyle(.plain)
                                .offset(x: 4, y: -4)
                            }
                        }
                    }
                    .padding(.horizontal, Spacing.m)
                    .padding(.vertical, Spacing.s)
                }
                .background(Color.secondaryBackground)
            }

            Divider()

            HStack {
                Spacer()
                Button {
                    guard captured.count < remainingSlots else { return }
                    controller.capturePhoto { data in
                        if let data { captured.append(data) }
                    }
                } label: {
                    Label("Snap Photo", systemImage: "camera.circle.fill")
                        .font(.uiBody.weight(.semibold))
                        .padding(.horizontal, Spacing.m)
                        .padding(.vertical, Spacing.s)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color.accentWarm)
                .disabled(!controller.isRunning || captured.count >= remainingSlots)
                Spacer()
            }
            .padding(Spacing.m)
            .background(Color.appBackground)
        }
        .task { await controller.start(forVideo: false) }
        .onDisappear { controller.stop() }
    }

    private func importImagesFromDisk() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            guard captured.count < remainingSlots else { break }
            if let data = try? Data(contentsOf: url) {
                captured.append(data)
            }
        }
    }
}

// MARK: - AVCaptureSession Controller & Preview

@MainActor
private final class MacCameraController: NSObject, ObservableObject, AVCapturePhotoCaptureDelegate, AVCaptureFileOutputRecordingDelegate {

    let session = AVCaptureSession()
    @Published var isRunning = false
    @Published var isRecording = false
    @Published var errorMessage: String?

    private let photoOutput = AVCapturePhotoOutput()
    private let movieOutput = AVCaptureMovieFileOutput()
    private var pendingPhotoHandler: ((Data?) -> Void)?
    private var pendingVideoHandler: ((URL?) -> Void)?
    private var configured = false

    func start(forVideo: Bool) async {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        if status == .notDetermined {
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            if !granted {
                errorMessage = "Camera access was denied. Enable Camera access for Argo in System Settings, or import files from disk."
                return
            }
        } else if status != .authorized {
            errorMessage = "Camera access is disabled. Enable Camera access for Argo in System Settings, or import files from disk."
            return
        }

        if forVideo {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        }

        if !configured {
            configureSession(forVideo: forVideo)
        }
        guard errorMessage == nil else { return }
        let captureSession = session
        await Task.detached(priority: .userInitiated) {
            if !captureSession.isRunning { captureSession.startRunning() }
        }.value
        isRunning = session.isRunning
    }

    func stop() {
        if movieOutput.isRecording { movieOutput.stopRecording() }
        let captureSession = session
        Task.detached(priority: .userInitiated) {
            if captureSession.isRunning { captureSession.stopRunning() }
        }
        isRunning = false
        isRecording = false
    }

    func capturePhoto(completion: @escaping (Data?) -> Void) {
        pendingPhotoHandler = completion
        let settings = AVCapturePhotoSettings()
        photoOutput.capturePhoto(with: settings, delegate: self)
    }

    func startVideoRecording() {
        guard !movieOutput.isRecording else { return }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).mov")
        try? FileManager.default.removeItem(at: url)
        movieOutput.startRecording(to: url, recordingDelegate: self)
        isRecording = true
    }

    func stopVideoRecording(completion: @escaping (URL?) -> Void) {
        pendingVideoHandler = completion
        movieOutput.stopRecording()
        isRecording = false
    }

    private func configureSession(forVideo: Bool) {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = forVideo ? .high : .photo

        guard let videoDevice = AVCaptureDevice.default(for: .video),
              let videoInput = try? AVCaptureDeviceInput(device: videoDevice),
              session.canAddInput(videoInput) else {
            errorMessage = "No camera was found on this Mac. You can still import photos or videos from disk."
            return
        }
        session.addInput(videoInput)

        if forVideo {
            if let audioDevice = AVCaptureDevice.default(for: .audio),
               let audioInput = try? AVCaptureDeviceInput(device: audioDevice),
               session.canAddInput(audioInput) {
                session.addInput(audioInput)
            }
            if session.canAddOutput(movieOutput) { session.addOutput(movieOutput) }
        } else {
            if session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }
        }
        configured = true
    }

    nonisolated func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let data = error == nil ? photo.fileDataRepresentation() : nil
        Task { @MainActor in
            let handler = self.pendingPhotoHandler
            self.pendingPhotoHandler = nil
            handler?(data)
        }
    }

    nonisolated func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL, from connections: [AVCaptureConnection], error: Error?) {
        let result: URL? = error == nil ? outputFileURL : nil
        Task { @MainActor in
            self.isRecording = false
            let handler = self.pendingVideoHandler
            self.pendingVideoHandler = nil
            handler?(result)
        }
    }
}

private struct MacCameraPreview: NSViewRepresentable {
    let session: AVCaptureSession

    func makeNSView(context: Context) -> NSView {
        let view = CameraPreviewNSView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class CameraPreviewNSView: NSView {
        let previewLayer = AVCaptureVideoPreviewLayer()
        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer = previewLayer
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    }
}

/// `Transferable` for receiving a library-picked video as a local file copy.
struct PickedVideo: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { video in
            SentTransferredFile(video.url)
        } importing: { received in
            let copy = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(UUID().uuidString).\(received.file.pathExtension)")
            try FileManager.default.copyItem(at: received.file, to: copy)
            return PickedVideo(url: copy)
        }
    }
}
