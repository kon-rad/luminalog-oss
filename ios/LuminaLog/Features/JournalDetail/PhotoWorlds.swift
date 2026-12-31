#if os(visionOS)
import SwiftUI
import PhotosUI
import CryptoKit

struct PhotoWorlds: View {
    let entry: JournalEntry
    let journals: JournalRepository
    let media: MediaUploader
    @EnvironmentObject private var services: AppServices
    @EnvironmentObject private var space: JournalSpace
    @Environment(\.openImmersiveSpace) private var open
    @State private var picked: PhotosPickerItem?
    @State private var selected = ""
    @State private var progress: String?
    @State private var failure: String?
    @State private var consent = false
    @State private var approvedPhoto = ""
    @State private var apiKey = ""
    @State private var operation: Task<Void, Never>?
    @State private var revision = 0

    private var photos: [MediaItem] { entry.media.filter { $0.kind == .image } }
    private var source: String { photos.first { $0.s3Key == selected }?.s3Key ?? photos.first?.s3Key ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if case .world = space.content {
                Button("Leave world") { space.content = nil }
            } else {
                PhotosPicker(selection: $picked, matching: .images) {
                    Label("Add photo to entry", systemImage: "photo.badge.plus")
                }
                .onChange(of: picked) { _, item in
                    if let item { run("Uploading photo…") { try await attach(item) } }
                }
                if !photos.isEmpty {
                    Text("Photo worlds").font(.headline)
                    ScrollView(.horizontal) {
                        LazyHStack {
                            ForEach(Array(photos.enumerated()), id: \.element.s3Key) { i, photo in
                                Button { selected = photo.s3Key; failure = nil } label: {
                                    VStack {
                                        WorldThumbnail(photo: photo, media: media)
                                            .frame(width: 124, height: 84).clipped()
                                        Label("Photo \(i+1)", systemImage: source == photo.s3Key ? "checkmark.circle.fill" : "circle")
                                    }
                                }
                            }
                        }
                    }
                    Text("Depth and unseen details are inferred. Move slightly for parallax in the splat. Look around from one spot in the panorama.")
                        .font(.callout)
                    HStack {
                        action(.splat, "3D splat")
                        action(.panorama, "360° panorama")
                    }.id(revision)
                }
            }
        }
        .disabled(progress != nil || (entry.processingStatus != nil && entry.processingStatus != .ready))
        .sheet(isPresented: $consent, onDismiss: { apiKey = "" }) {
            VStack(alignment: .leading, spacing: 20) {
                Text("Send this photo to fal and Google?").font(.title2)
                Text("Gemini will invent the rest of the scene. Only this resized photo, without its metadata, leaves Argo for generation. Provider privacy terms apply. Your fal account is billed for each generation, about USD 0.08. The key is used once and isn’t saved.")
                SecureField("Personal fal API key", text: $apiKey).textFieldStyle(.roundedBorder)
                HStack {
                    Button("Cancel") { consent = false }
                    Button("Send once and generate") {
                        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                        consent = false
                        start(.panorama, key: key)
                    }.disabled(apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.padding(32).frame(width: 540)
        }
        .onDisappear {
            operation?.cancel()
            apiKey = ""
            if case .world = space.content { space.content = nil }
        }
        if let progress { ProgressView(progress).frame(maxWidth: .infinity) }
        if let failure { Text(failure).foregroundStyle(.red) }
    }

    private func action(_ kind: WorldKind, _ title: String) -> some View {
        let saved = (try? store(kind, photo: source)).map { FileManager.default.fileExists(atPath: $0.url.path) } ?? false
        return Button((saved ? "Open " : "Create ") + title) {
            if !saved && kind == .panorama { approvedPhoto = source; consent = true }
            else { start(kind, key: nil) }
        }.disabled(space.content != nil)
    }

    private func check() throws {
        try Task.checkCancellation()
        guard services.auth.currentUserId == entry.userId, services.keys.ownerID == entry.userId,
              services.keys.currentDataKey != nil else { throw WorldFailure.owner }
    }

    private func current() async throws -> JournalEntry {
        try check()
        let items = try await journals.fetchEntries(ids: [entry.id])
        try check()
        guard let live = items.first(where: { $0.id == entry.id && $0.userId == entry.userId })
        else { throw WorldFailure.owner }
        return live
    }

    private func store(_ kind: WorldKind, photo: String) throws -> WorldStore {
        try check()
        guard let key = services.keys.currentDataKey else { throw WorldFailure.owner }
        return try WorldStore(root: URL.applicationSupportDirectory.appendingPathComponent("PhotoWorlds"),
                              key: key, owner: entry.userId, entry: entry.id, photo: photo, kind: kind)
    }

    private func run(_ status: String, _ work: @escaping @MainActor () async throws -> Void) {
        guard progress == nil else { return }
        progress = status
        failure = nil
        operation = Task { @MainActor in
            defer { progress = nil; picked = nil; revision += 1 }
            do { try await work() }
            catch is CancellationError {}
            catch { failure = error.localizedDescription + " Select the action again to retry." }
        }
    }

    private func attach(_ item: PhotosPickerItem) async throws {
        guard let bytes = try await item.loadTransferable(type: Data.self),
              let type = item.supportedContentTypes.first(where: { $0.conforms(to: .image) }),
              let ext = type.preferredFilenameExtension else { throw WorldFailure.invalid }
        _ = try WorldGeometry.decode(bytes, limit: 64)
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        defer { try? FileManager.default.removeItem(at: url) }
        try bytes.write(to: url, options: .completeFileProtection)
        _ = try await current()
        let attached = try await media.upload(fileURL: url, kind: .image, journalId: entry.id)
        let live = try await current()
        try await journals.appendPhoto(id: live.id, item: attached)
        selected = attached.s3Key
    }

    private func start(_ kind: WorldKind, key: String?) {
        let photo = key == nil ? source : approvedPhoto
        run("Opening photo…") {
            let live = try await current()
            guard live.media.contains(where: { $0.kind == .image && $0.s3Key == photo }) else { throw WorldFailure.owner }
            let cache = try store(kind, photo: photo)
            let result: Data
            if FileManager.default.fileExists(atPath: cache.url.path) {
                do { result = try cache.load() }
                catch { try? FileManager.default.removeItem(at: cache.url); throw WorldFailure.invalid }
            } else {
                let url = try await media.localFileURL(for: photo)
                let image = try WorldGeometry.decode(Data(contentsOf: url), limit: 1024)
                try check()
                switch kind {
                case .splat:
                    progress = "Estimating depth on device…"
                    result = try await Task.detached { try WorldGeometry.splat(image) }.value
                case .panorama:
                    guard let key else { throw WorldFailure.invalid }
                    progress = "Generating with Gemini…"
                    let jpeg = try WorldGeometry.encode(image, as: .jpeg)
                    struct Settings: Decodable { let model: String; let promptId: String }
                    guard let api = services.api else { throw WorldFailure.owner }
                    let settings: Settings = try await api.get(path: "/v1/ai/photo-world?models=server")
                    try check()
                    guard settings.promptId == "spherical-v1" else { throw WorldFailure.invalid }
                    let raw = try await WorldPanorama.generate(jpeg: jpeg, key: key, model: settings.model)
                    progress = "Joining edges and poles…"
                    result = try await Task.detached { try WorldGeometry.panorama(raw) }.value
                }
                try check()
                try cache.save(result)
            }
            let latest = try await current()
            guard latest.media.contains(where: { $0.kind == .image && $0.s3Key == photo }),
                  space.content == nil else { throw WorldFailure.owner }
            space.content = .world(kind, result)
            switch await open(id: "journal-space") {
            case .opened: break
            case .userCancelled: space.content = nil
            default: space.content = nil; failure = "Close other immersive apps and try again."
            }
        }
    }
}

private struct WorldThumbnail: View {
    let photo: MediaItem
    let media: MediaUploader
    @State private var thumbnail: CGImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let thumbnail {
                Image(decorative: thumbnail, scale: 1).resizable().scaledToFill()
            } else if failed {
                Image(systemName: "photo.badge.exclamationmark")
            } else {
                ProgressView()
            }
        }
        .task(id: photo.s3Key) {
            do {
                let url = try await media.localFileURL(for: photo.thumbnailS3Key ?? photo.s3Key)
                thumbnail = try WorldGeometry.decode(Data(contentsOf: url), limit: 256)
            } catch { failed = true }
        }
    }
}
#endif
