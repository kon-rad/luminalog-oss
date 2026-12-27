import AppIntents
import SwiftUI
import WidgetKit

private struct Moment: TimelineEntry {
    let date: Date
    let snapshot: MirrorSnapshot?
    var expiredMode: MirrorSnapshot.Visualization? = nil
    var mode: MirrorSnapshot.Visualization { snapshot?.visualization ?? expiredMode ?? .constellation }
    var selection: Int? = nil
    var index: Int {
        guard let snapshot else { return 0 }
        if let selection, snapshot.echoes.indices.contains(selection) { return selection }
        return snapshot.echoes.lastIndex { $0.date <= date } ?? 0
    }
    var echo: MirrorSnapshot.Echo? {
        guard let snapshot, snapshot.echoes.indices.contains(index) else { return nil }
        return snapshot.echoes[index]
    }

    static func current(at now: Date, snapshot: MirrorSnapshot?) -> Moment {
        var moment = Moment(date: now, snapshot: snapshot)
        if let group = snapshot?.pageGroup,
           let page = UserDefaults.standard.dictionary(forKey: "mirrorPage"),
           page["group"] as? String == group, page["slot"] as? Int == moment.index {
            moment.selection = page["index"] as? Int
        }
        return moment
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
        completion(context.isPreview ? sample : Moment.current(at: .now, snapshot: MirrorSnapshot.read()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<Moment>) -> Void) {
        let now = Date()
        let snapshot = MirrorSnapshot.read()
        var moments = [Moment.current(at: now, snapshot: snapshot)]
        if let snapshot {
            for echo in snapshot.echoes where echo.date > now && echo.date < snapshot.expires {
                moments.append(Moment(date: echo.date, snapshot: snapshot))
            }
            moments.append(Moment(date: snapshot.expires, snapshot: nil, expiredMode: snapshot.visualization))
        }
        completion(Timeline(entries: moments, policy: .after(now.addingTimeInterval(3600))))
    }
}

struct MirrorPageIntent: AppIntent {
    static var title: LocalizedStringResource = "Show Daily Mirror reflection"
    static var isDiscoverable: Bool { false }
    @Parameter(title: "Day") var group: String
    @Parameter(title: "Page") var index: Int

    init() {}
    init(group: String, index: Int) {
        self.group = group
        self.index = index
    }

    func perform() async throws -> some IntentResult {
        guard let snapshot = MirrorSnapshot.read(), snapshot.pageGroup == group,
              snapshot.echoes.indices.contains(index) else { return .result() }
        let slot = Moment(date: .now, snapshot: snapshot).index
        UserDefaults.standard.set(["group": group, "slot": slot, "index": index], forKey: "mirrorPage")
        return .result()
    }
}

private struct TimelineMap: View {
    let snapshot: MirrorSnapshot?

    var body: some View {
        if let snapshot, !snapshot.stars.isEmpty {
            let split = max(0, min(snapshot.referenceCount ?? 0, snapshot.edges.count))
            JournalMapCanvas(points: snapshot.stars, personas: Set(snapshot.personaIndices ?? []),
                             references: Array(snapshot.edges.prefix(split)),
                             related: Array(snapshot.edges.dropFirst(split)))
                .background(JournalMapCanvas.backgroundStyle)
                .clipShape(RoundedRectangle(cornerRadius: 12))
        } else {
            Image(systemName: "map").font(.largeTitle).foregroundStyle(.orange)
        }
    }
}

private struct ReflectionPanel: View {
    let entry: Moment

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Link(destination: URL(string: "com.konradgnat.luminalog://mirror/" + (entry.echo?.id ?? ""))!) {
                VStack(alignment: .leading, spacing: 3) {
                    Label("Daily Mirror", systemImage: "sun.max.fill")
                        .font(.caption.bold()).foregroundStyle(.orange)
                    Text(entry.echo?.text ?? (entry.snapshot == nil
                         ? "Open Argo to refresh. Enable the widget in Settings."
                         : "No reflections today. Open Mirror history."))
                        .font(.system(.subheadline, design: .serif))
                        .lineLimit(5).minimumScaleFactor(0.78)
                        .multilineTextAlignment(.leading)
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
            if let snapshot = entry.snapshot, let group = snapshot.pageGroup, snapshot.echoes.count > 1 {
                HStack(spacing: 0) {
                    arrow(-1, group, snapshot.echoes.count)
                    Spacer(minLength: 0)
                    Text("\(entry.index + 1) / \(snapshot.echoes.count)")
                        .font(.caption.monospacedDigit())
                    Spacer(minLength: 0)
                    arrow(1, group, snapshot.echoes.count)
                }
            }
        }
    }

    private func arrow(_ step: Int, _ group: String, _ count: Int) -> some View {
        Button(intent: MirrorPageIntent(group: group, index: (entry.index + step + count) % count)) {
            Image(systemName: step < 0 ? "chevron.left" : "chevron.right")
                .font(.caption.bold()).frame(width: 40, height: 28)
                .background(.white.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(step < 0 ? "Previous reflection" : "Next reflection")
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
                ReflectionPanel(entry: entry)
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
