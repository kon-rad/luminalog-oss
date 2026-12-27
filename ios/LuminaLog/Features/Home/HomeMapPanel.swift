import SwiftUI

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
    private let journal = JournalMapCanvas.journal
    private let chat = JournalMapCanvas.chat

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
        .background(JournalMapCanvas.backgroundStyle)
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
            JournalMapCanvas(points: map.points, personas: map.personas,
                             references: map.directEdges, related: map.similarityEdges,
                             view: view, focus: focus)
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
