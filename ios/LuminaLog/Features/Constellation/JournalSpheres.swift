#if os(visionOS)
import SwiftUI
import RealityKit
import AVKit
import ImageIO

private extension JournalType {
    var hue: UIColor {
        switch self {
        case .text: .systemCyan
        case .voice: .systemOrange
        case .video: .systemPurple
        case .image: .systemMint
        case .hand: .systemPink
        }
    }
    var symbol: String {
        switch self {
        case .text: "text.alignleft"
        case .voice: "waveform"
        case .video: "film"
        case .image: "photo"
        case .hand: "pencil.tip"
        }
    }
}

struct SphereLaunch: View {
    let graph: JournalGraph
    let journals: JournalRepository
    let media: MediaUploader
    let select: (String) -> Void

    var body: some View {
        VStack(spacing: 24) {
            Spacer()
            Text("Journal spheres").font(.largeTitle)
            Text("Larger spheres hold more words. Pinch to zoom, drag to explore or select an entry to bring it closer.")
                .multilineTextAlignment(.center).frame(maxWidth: 480)
            HStack {
                ForEach(JournalType.allCases, id: \.rawValue) { type in
                    Label(type == .hand ? "Handwriting" : type.rawValue.capitalized, systemImage: type.symbol)
                        .foregroundStyle(Color(uiColor: type.hue))
                }
            }
            EnterJournalSpace(content: .spheres(graph, journals, media, select))
            Spacer()
        }.padding()
    }
}

struct JournalSpheres: View {
    let graph: JournalGraph
    let journals: JournalRepository
    let media: MediaUploader
    let exit: (String?) -> Void

    @State private var page = 0
    @State private var entries: [JournalEntry] = []
    @State private var focused: String?
    @State private var playOnFocus = false
    @State private var failed = false
    @State private var retry = 0
    @State private var scale: Float = 1
    @State private var offset = SIMD3<Float>.zero
    @State private var rotation: Float = 0
    @StateObject private var playback = SpherePlayback()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var zoom: CGFloat = 1
    @GestureState private var drag: CGSize = .zero
    private let pageSize = 12
    private var pages: Int { max(1, (graph.nodes.count + pageSize - 1) / pageSize) }

    var body: some View {
        RealityView { content, attachments in
            if let tools = attachments.entity(for: "tools") {
                tools.position = [0, 0.91, -1.15]
                content.add(tools)
            }
            let mesh = MeshResource.generateSphere(radius: 1)
            for (i, entry) in entries.enumerated() {
                let ball = ModelEntity(mesh: mesh, materials: [SimpleMaterial(color: entry.type.hue, roughness: 0.32, isMetallic: false)])
                ball.name = "orb-\(i)"
                ball.components.set(InputTargetComponent())
                ball.components.set(HoverEffectComponent())
                ball.components.set(CollisionComponent(shapes: [.generateSphere(radius: 1)]))
                content.add(ball)
                if let label = attachments.entity(for: entry.id) {
                    label.name = "card-\(i)"
                    content.add(label)
                }
            }
        } update: { content, _ in
            let factor = max(0.55, min(1.65, scale * Float(zoom)))
            let shift = pan(drag)
            for entity in content.entities {
                guard let index = Int(entity.name.split(separator: "-").last ?? ""),
                      entries.indices.contains(index) else { continue }
                let entry = entries[index]
                let close = focused == entry.id
                entity.isEnabled = focused == nil || close
                guard entity.isEnabled else { continue }
                let col = Float(index % 4) - 1.5
                let row = Float(index / 4) - 1
                let point = SIMD3<Float>(col * 0.41, -row * 0.36, -abs(col) * 0.09)
                let turn = simd_quatf(angle: rotation, axis: [0,1,0])
                let center = close ? SIMD3<Float>(-0.32, 1.45, -1.25) :
                    SIMD3<Float>(0, 1.57, -1.85) + shift + turn.act(point) * factor
                if entity is ModelEntity {
                    // Square-root scaling in metres preserves short and empty entries.
                    let radius = min(0.112, 0.038 + 0.002 * sqrt(Float(max(0, entry.wordCount))))
                    let pulse: Float = close && !reduceMotion ? 1 + playback.power * 0.34 : 1
                    entity.scale = SIMD3(repeating: radius * (close ? 1.7 : factor) * pulse)
                    entity.position = center
                } else {
                    entity.position = close ? [0.19, 1.46, -1.12] : center + [0, -0.117 * factor, 0.12 * factor]
                    entity.scale = SIMD3(repeating: close ? 1 : factor * 0.65)
                }
            }
        } attachments: {
            Attachment(id: "tools") { controls }
            ForEach(entries) { entry in
                Attachment(id: entry.id) {
                    if focused == entry.id {
                        SphereDetail(entry: entry, media: media, playback: playback, playOnFocus: playOnFocus) { exit(entry.id) }
                    } else {
                        Button { focus(entry.id, play: entry.type == .voice) } label: {
                            HStack {
                                if entry.type == .hand || entry.type == .image || entry.type == .video {
                                    SpherePreview(entry: entry, media: media)
                                        .frame(width: 82, height: 68).clipShape(.rect(cornerRadius: 12))
                                }
                                VStack(alignment: .leading) {
                                    Label(entry.displayTitle, systemImage: entry.type == .voice ? "play.circle.fill" : entry.type.symbol)
                                        .lineLimit(1)
                                    Text("\(entry.wordCount) words").font(.caption)
                                }
                            }.frame(width: 255, height: 72)
                        }.accessibilityLabel("\(entry.type == .voice ? "Play recording" : entry.type.rawValue), \(entry.displayTitle), \(entry.wordCount) words")
                    }
                }
            }
        }
        .id(entries.map(\.id))
        .gesture(SpatialTapGesture().targetedToAnyEntity().onEnded { event in
            guard let i = Int(event.entity.name.dropFirst(4)), entries.indices.contains(i) else { return }
            focus(entries[i].id)
        })
        .simultaneousGesture(MagnifyGesture().targetedToAnyEntity()
            .updating($zoom) { v, state, _ in state = v.magnification }
            .onEnded { scale = min(1.65, max(0.55, scale * Float($0.magnification))) })
        .simultaneousGesture(DragGesture().targetedToAnyEntity()
            .updating($drag) { v, state, _ in state = v.translation }
            .onEnded { offset = pan($0.translation) })
        .task(id: "\(page)-\(retry)") { await load() }
        .onDisappear { playback.stop() }
    }

    private func pan(_ delta: CGSize) -> SIMD3<Float> {
        [max(-1, min(1, offset.x + Float(delta.width) / 650)),
         max(-0.6, min(0.6, offset.y - Float(delta.height) / 650)), 0]
    }

    private func focus(_ id: String?, play: Bool = false) {
        playOnFocus = play
        playback.stop()
        focused = id
    }

    private func load() async {
        failed = false
        entries = []
        let ids = graph.nodes.reversed().dropFirst(page * pageSize).prefix(pageSize).map(\.id)
        do {
            let batch = try await journals.fetchEntries(ids: ids)
            try Task.checkCancellation()
            let ordered = ids.compactMap { id in batch.first { $0.id == id } }
            failed = ordered.count != ids.count
            entries = ordered
        } catch { if !Task.isCancelled { failed = true } }
    }

    private var controls: some View {
        HStack {
            if focused != nil {
                Button("All spheres") { focus(nil) }
            } else {
                Button("Previous", systemImage: "chevron.left") { page -= 1 }.disabled(page == 0)
                Text("\(page + 1) / \(pages)").monospacedDigit()
                Button("Next", systemImage: "chevron.right") { page += 1 }.disabled(page + 1 >= pages)
                Button("Rotate", systemImage: "rotate.right") { rotation += .pi / 8 }
                Button("Reset") { scale = 1; rotation = 0; offset = .zero }
                if failed { Button("Retry missing entries") { retry += 1 } }
                else if entries.isEmpty { ProgressView() }
            }
            Button("Leave space") { playback.stop(); exit(nil) }
        }.padding().glassBackgroundEffect()
    }
}

private struct SpherePreview: View {
    let entry: JournalEntry
    let media: MediaUploader
    @State private var preview: UIImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            Color.black.opacity(0.2)
            if let preview {
                Image(uiImage: preview).resizable().scaledToFit()
                if entry.type == .video { Image(systemName: "play.circle.fill").font(.title) }
            } else if failed {
                Image(systemName: "photo.badge.exclamationmark")
            } else { ProgressView() }
        }.task(id: entry.id) {
            guard let item = entry.media.first(where: { $0.kind == .image || $0.kind == .video }) else {
                failed = true
                return
            }
            do {
                if let key = item.thumbnailS3Key, let url = try? await media.localFileURL(for: key) {
                    preview = await Self.thumbnail(url)
                }
                try Task.checkCancellation()
                guard preview == nil else { return }
                let url = try await media.localFileURL(for: item.s3Key)
                try Task.checkCancellation()
                if item.kind == .video {
                    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                    generator.appliesPreferredTrackTransform = true
                    generator.maximumSize = CGSize(width: 620, height: 420)
                    let frame = try await generator.image(at: .zero)
                    preview = UIImage(cgImage: frame.image)
                } else {
                    preview = await Self.thumbnail(url)
                }
                failed = preview == nil
            } catch { failed = !Task.isCancelled }
        }
    }

    nonisolated static func thumbnail(_ url: URL) async -> UIImage? {
        guard !Task.isCancelled, let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 720
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}

@MainActor
private final class SpherePlayback: ObservableObject {
    @Published var time = 0.0
    @Published var power: Float = 0
    @Published var playing = false
    @Published var duration = 0.0
    @Published var failed = false
    private var player: AVAudioPlayer?
    private var meter: Task<Void, Never>?

    func load(_ url: URL) throws {
        stop()
        let audio = try AVAudioPlayer(contentsOf: url)
        guard audio.duration > 0 else { throw URLError(.cannotDecodeContentData) }
        audio.isMeteringEnabled = true
        player = audio
        duration = audio.duration
    }

    func toggle() {
        guard let player else { return }
        if playing { pause(); return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback)
            try session.setActive(true)
            if time >= duration { seek(0) }
            guard player.play() else {
                try? session.setActive(false, options: .notifyOthersOnDeactivation)
                throw URLError(.cannotDecodeContentData)
            }
            failed = false
            playing = true
            meter = Task { [weak self, weak player] in
                while !Task.isCancelled, let player, let self {
                    guard player.isPlaying else {
                        if self.time >= self.duration - 0.15 { self.time = self.duration }
                        self.pause()
                        return
                    }
                    player.updateMeters()
                    self.power = min(1, max(0, (player.averagePower(forChannel: 0) + 50) / 50))
                    self.time = player.currentTime
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
        } catch { failed = true; pause() }
    }

    func seek(_ value: Double) {
        time = max(0, min(duration, value))
        player?.currentTime = time
    }

    func pause() {
        meter?.cancel()
        meter = nil
        player?.pause()
        if playing { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        power = 0
        playing = false
    }

    func stop() {
        pause()
        player = nil
        duration = 0
        time = 0
        failed = false
    }
}

private struct SphereDetail: View {
    let entry: JournalEntry
    let media: MediaUploader
    @ObservedObject var playback: SpherePlayback
    let playOnFocus: Bool
    let open: () -> Void
    @State private var video: AVPlayer?
    @State private var failed = false
    @State private var retry = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(entry.displayTitle, systemImage: entry.type.symbol).font(.title2).lineLimit(2)
            Text("\(entry.createdAt.formatted()) · \(entry.wordCount) words").font(.caption)
            if entry.type == .image || entry.type == .hand {
                SpherePreview(entry: entry, media: media).frame(height: 220).clipShape(.rect(cornerRadius: 18))
            } else if failed {
                Button("Media unavailable. Retry") { retry += 1 }
            } else if entry.type == .video {
                if let video { VideoPlayer(player: video).frame(height: 230).clipShape(.rect(cornerRadius: 18)) }
                else { ProgressView() }
            } else if entry.type == .voice {
                if playback.duration > 0 {
                    HStack {
                        Button { playback.toggle() } label: {
                            Label(playback.playing ? "Pause" : "Play", systemImage: playback.playing ? "pause.fill" : "play.fill")
                        }
                        Slider(value: Binding(get: { playback.time }, set: playback.seek), in: 0...playback.duration)
                            .accessibilityLabel("Recording position")
                        Text("\(clock(playback.time)) / \(clock(playback.duration))").monospacedDigit()
                    }
                    if playback.failed { Text("Playback failed. Tap Play to retry.") }
                } else { ProgressView() }
            }
            ScrollView {
                Text(entry.content.isEmpty ? (entry.type == .voice ? "No transcript available" : "No text available") : entry.content)
                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }.frame(height: 165)
            Button("Open full entry") { stop(); open() }
        }
        .padding(26).frame(width: 570).glassBackgroundEffect()
        .task(id: retry) {
            guard entry.type == .voice || entry.type == .video else { return }
            failed = false
            let kind: MediaKind = entry.type == .voice ? .audio : .video
            guard let item = entry.media.first(where: { $0.kind == kind }) else { failed = true; return }
            do {
                let url = try await media.localFileURL(for: item.s3Key)
                try Task.checkCancellation()
                if kind == .audio {
                    try playback.load(url)
                    if playOnFocus { playback.toggle() }
                }
                else { video = AVPlayer(url: url) }
            } catch { failed = !Task.isCancelled }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { _ in
            playback.pause()
            video?.pause()
        }
        .onDisappear { stop() }
    }

    private func stop() {
        playback.stop()
        video?.pause()
        video = nil
    }

    private func clock(_ seconds: Double) -> String {
        String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60)
    }
}
#endif
