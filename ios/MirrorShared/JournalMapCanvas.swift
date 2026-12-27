import SwiftUI

struct MapCamera {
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

struct JournalMapCanvas: View {
    static let journal = Color(red: 1, green: 0.74, blue: 0.44)
    static let chat = Color(red: 0.35, green: 0.88, blue: 0.94)
    static let backgroundStyle = RadialGradient(colors: [Color(red: 0.10, green: 0.16, blue: 0.22), Color(red: 0.025, green: 0.04, blue: 0.08)], center: .center, startRadius: 0, endRadius: 320)

    let points: [SIMD3<Double>]
    let personas: Set<Int>
    let references: [SIMD2<Int>]
    let related: [SIMD2<Int>]
    var view = MapCamera()
    var focus: Int? = nil

    var body: some View {
        Canvas { context, size in
            let projected = points.map { view.project($0, in: size) }
            let unit = min(1.0, min(size.width, size.height) / 250)
            let journal = Self.journal
            let chat = Self.chat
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
                axis.addLine(to: CGPoint(x: tip.x - 7 * unit * cos(angle + offset), y: tip.y - 7 * unit * sin(angle + offset)))
            }
            context.stroke(axis, with: .color(.white.opacity(0.28)), lineWidth: 1)
            var neighbors = Set<Int>()
            for (edges, dashed) in [(related, true), (references, false)] {
                var path = Path()
                for edge in edges where focus == nil || edge.x == focus || edge.y == focus {
                    guard projected.indices.contains(edge.x), projected.indices.contains(edge.y) else { continue }
                    neighbors.insert(edge.x)
                    neighbors.insert(edge.y)
                    path.move(to: projected[edge.x].point)
                    path.addLine(to: projected[edge.y].point)
                }
                let opacity = focus != nil ? 0.85 : (dashed ? 0.19 : 0.55)
                context.stroke(path, with: .color(.white.opacity(opacity)),
                               style: StrokeStyle(lineWidth: (dashed ? 0.8 : 1.2) * unit, dash: dashed ? [3 * unit, 3 * unit] : []))
            }
            for i in projected.indices.sorted(by: { projected[$0].depth < projected[$1].depth }) {
                let (p, depth) = projected[i]
                let persona = personas.contains(i)
                let color = persona ? chat : journal
                let r = ((persona ? 4.6 : 3.4) + depth * 1.2) * unit
                let rect = CGRect(x: p.x - r, y: p.y - r, width: 2*r, height: 2*r)
                let dim = focus != nil && focus != i && !neighbors.contains(i)
                context.fill(Path(ellipseIn: rect.insetBy(dx: -3 * unit, dy: -3 * unit)), with: .color(color.opacity(dim ? 0 : 0.13)))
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
