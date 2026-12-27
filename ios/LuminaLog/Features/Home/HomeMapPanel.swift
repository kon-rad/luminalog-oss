import SwiftUI

private struct MapCamera {
    var yaw = -0.22
    var pitch = 0.14
    var zoom = 1.0
    var pan = CGSize.zero

    func project(_ v: SIMD3<Double>, in size: CGSize) -> (point: CGPoint, depth: Double) {
        let scale = min(size.width * 0.39, size.height * 0.44) * zoom
        let x = v.x * cos(yaw) + v.z * sin(yaw)
        let z = v.z * cos(yaw) - v.x * sin(yaw)
        let y = v.y * cos(pitch) - z * sin(pitch)
        let depth = v.y * sin(pitch) + z * cos(pitch)
        let factor = scale * 5 / (5 - depth)
        return (CGPoint(x: size.width / 2 + pan.width + factor * x,
                        y: size.height / 2 + pan.height + factor * y), depth)
    }
}

struct HomeMapPanel: View {
    @ObservedObject var model: HomeMapModel
    let expand: (() -> Void)?
    let refresh: () -> Void
    let open: (HomeMap.Item) -> Void
    @State private var camera = MapCamera()
    @State private var moving = false
    @State private var selected: String?
    @GestureState private var drag = CGSize.zero
    @GestureState private var magnification = 1.0
    private let journal = HomeMapPlot.journal
    private let chat = HomeMapPlot.chat

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Journal", systemImage: "circle.fill").foregroundStyle(journal)
                Label("Persona", systemImage: "diamond.fill").foregroundStyle(chat)
                Spacer()
                if model.loading { ProgressView().tint(.white).controlSize(.small) }
                else { Button("Refresh", systemImage: "arrow.clockwise", action: refresh).labelStyle(.iconOnly).frame(width: 44, height: 44) }
                if let expand {
                    Button("Expand map", systemImage: "arrow.up.left.and.arrow.down.right", action: expand)
                        .labelStyle(.iconOnly).frame(width: 36, height: 44)
                }
            }
            .font(.caption.bold())
            .padding(.horizontal, 14)
            if let map = model.map, !map.items.isEmpty {
                plot(map)
                if let i = map.items.firstIndex(where: { $0.id == selected }) {
                    let item = map.items[i]
                    HStack {
                        VStack(alignment: .leading) {
                            Text(item.title.isEmpty ? (item.persona ? "Persona conversation" : "Journal entry") : item.title)
                                .font(.subheadline.bold()).lineLimit(2)
                            Text(item.date.formatted(date: .abbreviated, time: .shortened)).font(.caption)
                        }
                        Spacer()
                        Button("Open") { open(item) }
                        Button("Clear", systemImage: "xmark") { selected = nil }.labelStyle(.iconOnly)
                    }.padding(.horizontal)
                } else {
                    HStack {
                        if let first = map.items.first, let last = map.items.last {
                            Text(first.date, format: .dateTime.month(.abbreviated).day().year())
                            Image(systemName: "arrow.right")
                            Text(last.date, format: .dateTime.month(.abbreviated).day().year())
                        }
                    }.font(.caption).foregroundStyle(.white.opacity(0.8))
                }
                HStack {
                    Button(moving ? "Pan" : "Rotate", systemImage: moving ? "hand.draw" : "rotate.3d") { moving.toggle() }
                        .accessibilityHint("Switch between rotating and panning")
                    Spacer()
                    Button("Zoom out", systemImage: "minus.magnifyingglass") { camera.zoom = max(0.4, camera.zoom / 1.5) }.labelStyle(.iconOnly)
                    Button("Zoom in", systemImage: "plus.magnifyingglass") { camera.zoom = min(32, camera.zoom * 1.5) }.labelStyle(.iconOnly)
                    Button("Reset", systemImage: "scope") {
                        camera = MapCamera()
                        moving = false
                        selected = nil
                    }.labelStyle(.iconOnly)
                }
                .font(.subheadline)
                .buttonStyle(.bordered)
                .padding(10)
            } else {
                Spacer()
                if model.failed { Button("Couldn’t load map. Retry", action: refresh) }
                else if model.loading { Text("Loading map…") }
                else { Text("Your first journal entry or persona conversation will appear here.") }
                Spacer()
            }
        }
        .multilineTextAlignment(.center)
        .foregroundStyle(.white)
        .tint(.white)
        .background(HomeMapPlot.backdrop)
        .clipShape(RoundedRectangle(cornerRadius: CornerRadius.xLarge, style: .continuous))
    }

    private func translating(_ delta: CGSize) -> MapCamera {
        var result = camera
        if moving {
            result.pan.width += delta.width
            result.pan.height += delta.height
        } else {
            result.yaw += delta.width / 100
            result.pitch -= delta.height / 100
        }
        return result
    }

    private func plot(_ map: HomeMap) -> some View {
        GeometryReader { geometry in
            let view = currentCamera
            let projected = map.points.map { view.project($0, in: geometry.size) }
            let focus = map.items.firstIndex { $0.id == selected }
            HomeMapPlot(map: map, view: view, projected: projected, focus: focus)
            .clipped()
            .contentShape(Rectangle())
            .gesture(DragGesture().updating($drag) { value, delta, _ in delta = value.translation }
                .onEnded { camera = translating($0.translation) })
            .simultaneousGesture(MagnifyGesture().updating($magnification) { value, factor, _ in factor = value.magnification }
                .onEnded { camera.zoom = min(32, max(0.4, camera.zoom * $0.magnification)) })
            .onTapGesture { location in
                func distance(_ i: Int) -> Double {
                    hypot(projected[i].point.x - location.x, projected[i].point.y - location.y)
                }
                if let i = projected.indices.min(by: { distance($0) < distance($1) }), distance(i) < 20 {
                    selected = map.items[i].id
                } else { selected = nil }
            }
            .accessibilityElement()
            .accessibilityLabel("Map, \(map.items.count) items. Solid lines are references. Dashed lines are similar entries.")
            .accessibilityValue(focus.map { map.items[$0].title } ?? "No selection")
            .accessibilityAdjustableAction { direction in
                let index = focus ?? (direction == .increment ? -1 : map.items.count)
                selected = map.items[min(map.items.count - 1, max(0, index + (direction == .increment ? 1 : -1)))].id
            }
        }
    }

    private var currentCamera: MapCamera {
        var result = translating(drag)
        result.zoom = min(32, max(0.4, camera.zoom * magnification))
        return result
    }
}

// Home and the widget image use the same camera, geometry and drawing code.
private struct HomeMapPlot: View {
    let map: HomeMap
    let view: MapCamera
    let projected: [(point: CGPoint, depth: Double)]
    let focus: Int?
    static let journal = Color(red: 1, green: 0.74, blue: 0.44)
    static let chat = Color(red: 0.35, green: 0.88, blue: 0.94)

    static let backdrop = RadialGradient(colors: [Color(red: 0.10, green: 0.16, blue: 0.22), Color(red: 0.025, green: 0.04, blue: 0.08)], center: .center, startRadius: 0, endRadius: 320)

    var body: some View {
        Canvas { context, size in
            var axis = Path()
            axis.move(to: view.project(SIMD3(-1.1, 0, 0), in: size).point)
            axis.addLine(to: view.project(SIMD3(1.1, 0, 0), in: size).point)
            for tick in -5...5 {
                let x = Double(tick) / 5
                axis.move(to: view.project(SIMD3(x, -0.025, 0), in: size).point)
                axis.addLine(to: view.project(SIMD3(x, 0.025, 0), in: size).point)
            }
            let tip = view.project(SIMD3(1.1, 0, 0), in: size).point
            let base = view.project(SIMD3(1, 0, 0), in: size).point
            let angle = atan2(tip.y - base.y, tip.x - base.x)
            for offset in [-0.5, 0.5] {
                axis.move(to: tip)
                axis.addLine(to: CGPoint(x: tip.x - 7 * cos(angle + offset), y: tip.y - 7 * sin(angle + offset)))
            }
            context.stroke(axis, with: .color(.white.opacity(0.28)), lineWidth: 1)
            var neighbors = Set<Int>()
            for (edges, dashed) in [(map.related, true), (map.references, false)] {
                var path = Path()
                for edge in edges where focus == nil || edge.a == focus || edge.b == focus {
                    neighbors.insert(edge.a)
                    neighbors.insert(edge.b)
                    path.move(to: projected[edge.a].point)
                    path.addLine(to: projected[edge.b].point)
                }
                let opacity = focus != nil ? 0.85 : (dashed ? 0.19 : 0.55)
                context.stroke(path, with: .color(.white.opacity(opacity)),
                               style: StrokeStyle(lineWidth: dashed ? 0.8 : 1.2, dash: dashed ? [3, 3] : []))
            }
            for i in projected.indices.sorted(by: { projected[$0].depth < projected[$1].depth }) {
                let (p, depth) = projected[i]
                let persona = map.items[i].persona
                let color = persona ? Self.chat : Self.journal
                let r = (persona ? 4.6 : 3.4) + depth * 1.2
                let rect = CGRect(x: p.x - r, y: p.y - r, width: 2*r, height: 2*r)
                let dim = focus != nil && focus != i && !neighbors.contains(i)
                context.fill(Path(ellipseIn: rect.insetBy(dx: -3, dy: -3)), with: .color(color.opacity(dim ? 0 : 0.13)))
                let mark = persona ? Path { path in
                    path.move(to: CGPoint(x: p.x, y: rect.minY))
                    path.addLine(to: CGPoint(x: rect.maxX, y: p.y))
                    path.addLine(to: CGPoint(x: p.x, y: rect.maxY))
                    path.addLine(to: CGPoint(x: rect.minX, y: p.y))
                    path.closeSubpath()
                } : Path(ellipseIn: rect)
                context.fill(mark, with: .color(color.opacity(dim ? 0.18 : 0.85 + depth * 0.1)))
                if focus == i {
                    context.stroke(Path(ellipseIn: rect.insetBy(dx: -5, dy: -5)), with: .color(.white), lineWidth: 2)
                }
            }
        }
    }
}

extension HomeMapPanel {
    @MainActor static func widgetImage(_ map: HomeMap) -> Data? {
        guard !map.items.isEmpty else { return nil }
        let size = CGSize(width: 340, height: 256)
        let camera = MapCamera()
        let plot = HomeMapPlot(map: map, view: camera,
                               projected: map.points.map { camera.project($0, in: size) }, focus: nil)
            .frame(width: size.width, height: size.height)
            .background(HomeMapPlot.backdrop)
        return ImageRenderer(content: plot).uiImage?.pngData()
    }
}
