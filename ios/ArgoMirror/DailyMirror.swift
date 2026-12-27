import SwiftUI
import WidgetKit

private struct Moment: TimelineEntry {
    let date: Date
    let snapshot: MirrorSnapshot?
    var expiredMode: MirrorSnapshot.Visualization? = nil
    var mode: MirrorSnapshot.Visualization { snapshot?.visualization ?? expiredMode ?? .constellation }
    var echo: MirrorSnapshot.Echo? {
        snapshot?.echoes.last { $0.date <= date }
    }
}

private struct Provider: TimelineProvider {
    // The gallery always uses an illustration, even on an unlocked device.
    private var sample: Moment {
        let now = Date()
        let stars = (0..<32).map { i -> SIMD3<Double> in
            let angle = Double(i) * 2.4
            let radius = sqrt(Double(i) / 32)
            return .init(cos(angle) * radius, sin(angle) * radius, sin(angle * 3) * 0.55)
        }
        let edges = (1..<32).map { SIMD2<Int>($0, max(0, $0 - ($0 > 12 ? 8 : 5))) }
        let echo = MirrorSnapshot.Echo(date: now, id: "", text: "What gave you a little more room to breathe today?")
        return Moment(date: now, snapshot: MirrorSnapshot(expires: now.addingTimeInterval(3600),
                      echoes: [echo], stars: stars, edges: edges))
    }

    func placeholder(in context: Context) -> Moment { sample }

    func getSnapshot(in context: Context, completion: @escaping (Moment) -> Void) {
        completion(context.isPreview ? sample : Moment(date: .now, snapshot: MirrorSnapshot.read()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<Moment>) -> Void) {
        let now = Date()
        let snapshot = MirrorSnapshot.read()
        var moments = [Moment(date: now, snapshot: snapshot)]
        if let snapshot {
            for echo in snapshot.echoes where echo.date > now && echo.date < snapshot.expires {
                moments.append(Moment(date: echo.date, snapshot: snapshot))
            }
            moments.append(Moment(date: snapshot.expires, snapshot: nil, expiredMode: snapshot.visualization))
        }
        completion(Timeline(entries: moments, policy: .after(now.addingTimeInterval(3600))))
    }
}

private struct TimelineMap: View {
    let snapshot: MirrorSnapshot?

    var body: some View {
        Canvas { context, size in
            let stars = snapshot?.stars ?? []
            let personas = Set(snapshot?.personaIndices ?? [])
            let points = stars.map { p in
                CGPoint(x: size.width * (0.5 + 0.43 * p.x),
                        y: size.height * (0.5 - 0.12 * p.x + 0.43 * p.y + 0.16 * p.z))
            }
            var axis = Path()
            axis.move(to: CGPoint(x: 0, y: size.height * 0.64))
            axis.addLine(to: CGPoint(x: size.width, y: size.height * 0.36))
            context.stroke(axis, with: .color(.white.opacity(0.4)), lineWidth: 1)
            for (index, edge) in (snapshot?.edges ?? []).enumerated() {
                guard points.indices.contains(edge.x), points.indices.contains(edge.y) else { continue }
                var path = Path()
                path.move(to: points[edge.x])
                path.addLine(to: points[edge.y])
                let direct = index < (snapshot?.referenceCount ?? 0)
                context.stroke(path, with: .color(.white.opacity(direct ? 0.56 : 0.24)),
                               style: StrokeStyle(lineWidth: 1, dash: direct ? [] : [2, 3]))
            }
            for i in points.indices {
                let r = 2.3 + stars[i].z
                let rect = CGRect(x: points[i].x - r, y: points[i].y - r, width: 2*r, height: 2*r)
                context.fill(Path(ellipseIn: rect), with: .color(personas.contains(i) ? .cyan : .orange))
            }
        }
        .overlay {
            if snapshot?.stars.isEmpty != false {
                Image(systemName: "map").font(.largeTitle).foregroundStyle(.orange)
            }
        }
    }
}

private struct Sky: View {
    let snapshot: MirrorSnapshot?

    var body: some View {
        Canvas { context, size in
            let stars = snapshot?.stars ?? []
            let radius = min(size.width, size.height) * 0.44
            let points = stars.map { star in
                let scale = radius / (1.1 - star.z * 0.36)
                return CGPoint(x: size.width / 2 + star.x * scale, y: size.height / 2 + star.y * scale)
            }
            for edge in snapshot?.edges ?? [] where points.indices.contains(edge.x) && points.indices.contains(edge.y) {
                var path = Path()
                path.move(to: points[edge.x])
                path.addLine(to: points[edge.y])
                context.stroke(path, with: .color(.orange.opacity(0.46)), lineWidth: 0.75)
            }
            for i in stars.indices.sorted(by: { stars[$0].z < stars[$1].z }) {
                let depth = (stars[i].z + 1) / 2
                let color: Color = depth > 0.62 ? .orange : .white
                let point = points[i]
                for factor in [3.2, 1.0] {
                    let r = (0.9 + depth * 2.4) * factor
                    let rect = CGRect(x: point.x - r, y: point.y - r, width: 2*r, height: 2*r)
                    context.fill(Path(ellipseIn: rect), with: .color(color.opacity(factor > 1 ? 0.09 : 0.4 + 0.6 * depth)))
                }
            }
        }
        .overlay {
            if snapshot?.stars.isEmpty != false {
                Image(systemName: "sparkles").font(.largeTitle).foregroundStyle(.orange)
            }
        }
    }
}

@main
struct DailyMirror: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: MirrorSnapshot.kind, provider: Provider()) { entry in
            HStack(spacing: 8) {
                Link(destination: URL(string: "com.konradgnat.luminalog://mirror/" + (entry.echo?.id ?? ""))!) {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Daily Mirror", systemImage: "sun.max.fill")
                            .font(.caption.bold()).foregroundStyle(.orange)
                        Text(entry.echo?.text ?? (entry.snapshot == nil
                             ? "Open Argo to refresh. Enable the widget in Settings."
                             : "Open Mirror history"))
                            .font(.system(.body, design: .serif))
                            .lineLimit(5).minimumScaleFactor(0.8)
                            .multilineTextAlignment(.leading)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                }
                Link(destination: URL(string: entry.mode == .map
                     ? "com.konradgnat.luminalog://map" : "com.konradgnat.luminalog://constellation")!) {
                    VStack(spacing: 2) {
                        if entry.mode == .map {
                            TimelineMap(snapshot: entry.snapshot)
                        } else {
                            Sky(snapshot: entry.snapshot)
                        }
                        Text(entry.mode.rawValue).font(.caption2.weight(.medium)).lineLimit(1)
                    }.frame(maxWidth: 125)
                }.accessibilityLabel(entry.mode == .map ? "Open journal map" : "Open 3D constellation")
            }
            .foregroundStyle(.white)
            .privacySensitive()
            .containerBackground(for: .widget) {
                RadialGradient(colors: [Color(red: 0.25, green: 0.18, blue: 0.15), Color(white: 0.065)],
                               center: UnitPoint(x: 0.78, y: 0.45), startRadius: 0, endRadius: 158)
            }
        }
        .configurationDisplayName("Daily Mirror")
        .description("See your reflection and open your Map or Constellation. Enable previews in Argo Settings.")
        .supportedFamilies([.systemMedium])
    }
}
