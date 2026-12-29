#if os(visionOS)
import SwiftUI
import RealityKit

@MainActor
final class JournalSpace: ObservableObject {
    enum Content {
        case graph(JournalGraph, Bool, (String) -> Void)
        case spheres(JournalGraph, JournalRepository, MediaUploader, (String) -> Void)
        case call(VoiceCallViewModel, JournalCompanion)
    }
    @Published var content: Content?
}

struct JournalSpaceButton: View {
    let graph: JournalGraph
    let timeline: Bool
    let select: (String) -> Void
    var body: some View {
        EnterJournalSpace(content: .graph(graph, timeline, select))
            .id(timeline)
    }
}

struct EnterJournalSpace: View {
    let content: JournalSpace.Content
    @EnvironmentObject private var space: JournalSpace
    @Environment(\.openImmersiveSpace) private var open
    @Environment(\.dismissImmersiveSpace) private var close
    @State private var failed = false
    @State private var opening = false

    var body: some View {
        Button {
            Task {
                if space.content != nil {
                    await close()
                    space.content = nil
                    return
                }
                opening = true
                space.content = content
                let result = await open(id: "journal-space")
                opening = false
                switch result {
                case .opened: failed = false
                case .userCancelled: space.content = nil
                default: space.content = nil; failed = true
                }
            }
        } label: {
            Label(space.content == nil ? "Enter space" : "Leave space", systemImage: "visionpro")
        }
        .disabled(opening)
        .onDisappear {
            if space.content != nil {
                space.content = nil
                Task { await close() }
            }
        }
        if failed { Text("Couldn’t open this space. Close other immersive apps and try again.") }
    }
}

struct JournalSpaceView: View {
    @ObservedObject var space: JournalSpace
    @Environment(\.dismissImmersiveSpace) private var close
    @Environment(\.scenePhase) private var phase
    var body: some View {
        Group {
            switch space.content {
            case let .graph(graph, timeline, select):
                SpatialEntries(graph: graph, timeline: timeline) { id in
                    Task {
                        await close()
                        space.content = nil
                        select(id)
                    }
                }
            case let .spheres(graph, journals, media, select):
                JournalSpheres(graph: graph, journals: journals, media: media) { id in
                    Task {
                        await close()
                        space.content = nil
                        if let id { select(id) }
                    }
                }
            case let .call(model, person):
                SpatialCall(model: model, person: person)
            case nil: EmptyView()
            }
        }
        .onChange(of: space.content == nil) { _, empty in
            if empty { Task { await close() } }
        }
        .onDisappear { space.content = nil }
        .onChange(of: phase) { _, new in
            if new == .background {
                space.content = nil
                Task { await close() }
            }
        }
    }
}

// A bounded spring pass pulls linked entries together while retaining each
// entry's own anchor. Disconnected entries remain visible on the outer shell.
private enum SpatialLayout {
    static func positions(_ graph: JournalGraph, timeline: Bool) -> [SIMD3<Float>] {
        let start = graph.nodes.first?.timestamp ?? 0
        let span = (graph.nodes.last?.timestamp ?? start) - start
        var anchors = [SIMD3<Float>]()
        var indices = [String: Int]()
        for (i, node) in graph.nodes.enumerated() {
            indices[node.id] = i
            let angle = Float(i) * 2.399963
            let t = (Float(i) + 0.5) / Float(graph.nodes.count)
            let radius = timeline ? 0.1 + 0.32 * sqrt(Float(i % 61) / 61) : 0.6 * sqrt(4 * t * (1 - t))
            let x = timeline ? (span > 0 ? 1.8 * Float(((node.timestamp ?? start) - start) / span - 0.5) : 0) : 1.2 * (t - 0.5)
            anchors.append([x, radius * cos(angle), radius * sin(angle)])
        }
        guard !timeline else { return anchors }
        var points = anchors
        let edges = graph.links.compactMap { link -> (Int, Int)? in
            guard let a = indices[link.source], let b = indices[link.target] else { return nil }
            return (a,b)
        }
        for _ in 0..<12 {
            var offsets = Array(repeating: SIMD3<Float>.zero, count: points.count)
            for (a,b) in edges {
                let delta = points[b] - points[a]
                let step = delta * (1 - 0.16 / max(0.001, simd_length(delta)))
                offsets[a] += step
                offsets[b] -= step
            }
            for i in points.indices {
                points[i] += offsets[i] * (0.3 / Float(max(1, graph.nodes[i].degree)))
                points[i] += (anchors[i] - points[i]) * 0.18
            }
        }
        return points
    }
}

private struct SpatialEntries: View {
    let graph: JournalGraph
    let timeline: Bool
    let select: (String) -> Void
    @State private var rotation = Angle.zero
    @State private var scale: CGFloat = 1
    @GestureState private var drag: CGFloat = 0
    @GestureState private var zoom: CGFloat = 1

    var body: some View {
        RealityView { content, attachments in
            let root = Entity()
            root.position = [0, 1.35, -1.65]
            content.add(root)
            let blue = UnlitMaterial(color: .systemCyan)
            let gold = UnlitMaterial(color: .systemOrange)
            let sphere = MeshResource.generateSphere(radius: 0.014)
            let rod = MeshResource.generateBox(size: 1)
            @MainActor func line(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ material: UnlitMaterial) {
                let length = distance(a, b)
                guard length > 0.0001 else { return }
                let edge = ModelEntity(mesh: rod, materials: [material])
                edge.position = (a + b) / 2
                edge.scale = [0.001, 0.001, length]
                edge.orientation = simd_quatf(from: [0, 0, 1], to: (b - a) / length)
                root.addChild(edge)
            }
            var points: [String: SIMD3<Float>] = [:]
            let positions = SpatialLayout.positions(graph, timeline: timeline)
            for (node, point) in zip(graph.nodes, positions) {
                points[node.id] = point
                let star = ModelEntity(mesh: sphere, materials: [blue])
                star.position = point
                star.name = node.id
                star.components.set(InputTargetComponent())
                star.components.set(HoverEffectComponent())
                star.components.set(CollisionComponent(shapes: [.generateSphere(radius: 0.024)]))
                root.addChild(star)
            }
            for link in graph.links {
                if let a = points[link.source], let b = points[link.target] {
                    line(a, b, link.subject == nil ? blue : gold)
                }
            }
            if timeline {
                line([-0.9,-0.49,0], [0.9,-0.49,0], gold)
                if let dates = attachments.entity(for: "dates") {
                    dates.position = [0,-0.56,0]
                    root.addChild(dates)
                }
            }
        } update: { content, _ in
            guard let root = content.entities.first else { return }
            root.orientation = simd_quatf(angle: Float(rotation.radians + Double(drag) / 240), axis: [0,1,0])
            root.scale = SIMD3(repeating: Float(min(1.6, max(0.35, scale * zoom))))
        } attachments: {
            Attachment(id: "dates") {
                HStack {
                    Text(graph.nodes.first?.date ?? "")
                    Spacer()
                    Image(systemName: "arrow.right")
                    Spacer()
                    Text(graph.nodes.last?.date ?? "")
                }.font(.title).frame(width: 1200).padding().glassBackgroundEffect()
            }
        }
        .gesture(SpatialTapGesture().targetedToAnyEntity().onEnded { select($0.entity.name) })
        .simultaneousGesture(DragGesture().targetedToAnyEntity()
            .updating($drag) { value, state, _ in state = value.translation.width }
            .onEnded { rotation += .radians(Double($0.translation.width) / 240) })
        .simultaneousGesture(MagnifyGesture().targetedToAnyEntity()
            .updating($zoom) { value, state, _ in state = value.magnification }
            .onEnded { scale = min(1.6, max(0.35, scale * $0.magnification)) })
    }
}

private struct SpatialCall: View {
    @ObservedObject var model: VoiceCallViewModel
    let person: JournalCompanion
    @Environment(\.accessibilityReduceMotion) private var reduce
    var body: some View {
        RealityView { content, attachments in
            let orb = ModelEntity(mesh: .generateSphere(radius: 0.22), materials: [UnlitMaterial(color: .systemOrange)])
            orb.position = [0,1.48,-1.55]
            content.add(orb)
            if let panel = attachments.entity(for: "portrait") {
                panel.position = [0,1.41,-1.30]
                content.add(panel)
            }
        } update: { content, _ in
            let energy = !reduce && model.activeWaveformSource == .assistant ? Float(model.audioLevel) : 0
            content.entities.first?.scale = SIMD3(repeating: 1 + energy * 0.24)
        } attachments: {
            Attachment(id: "portrait") {
                VStack {
                    PersonaOrb(person: person, model: model).frame(width: 350, height: 350)
                    HStack {
                        Button(model.isMuted ? "Unmute" : "Mute") { model.toggleMute() }
                        Button("End call", role: .destructive) { Task { await model.endCall() } }
                    }.padding().glassBackgroundEffect()
                }
            }
        }
    }
}
#endif
