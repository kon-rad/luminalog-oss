import AppIntents
import SwiftUI
import WidgetKit

private struct Moment: TimelineEntry {
    let date: Date
    let snapshot: MirrorSnapshot?
    var expiredMode: MirrorSnapshot.Visualization? = nil
    var mode: MirrorSnapshot.Visualization { snapshot?.visualization ?? expiredMode ?? .constellation }
    private var selection = MirrorSnapshot.selectedID
    var echoes: [MirrorSnapshot.Echo] { snapshot?.echoes ?? [] }
    var index: Int {
        echoes.firstIndex { $0.id == selection } ?? echoes.lastIndex { $0.date <= date } ?? 0
    }
    var echo: MirrorSnapshot.Echo? { echoes.isEmpty ? nil : echoes[index] }

    init(date: Date, snapshot: MirrorSnapshot?, expiredMode: MirrorSnapshot.Visualization? = nil) {
        self.date = date
        self.snapshot = snapshot
        self.expiredMode = expiredMode
    }
}

struct PageMirrorIntent: AppIntent {
    static var title: LocalizedStringResource = "Change Daily Mirror reflection"
    static var isDiscoverable: Bool { false }

    @Parameter(title: "Reflection") var target: String
    init() {}
    init(target: String) { self.target = target }

    func perform() async throws -> some IntentResult {
        if MirrorSnapshot.read()?.echoes.contains(where: { $0.id == target }) == true {
            MirrorSnapshot.selectedID = target
        }
        return .result()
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

private struct ReflectionPanel: View {
    let entry: Moment

    private func reflection(_ size: CGFloat) -> some View {
        Text(entry.echo?.text ?? entry.snapshot?.emptyMessage ?? "Open Argo to refresh Daily Mirror.")
            .font(.system(size: size, design: .serif))
            .lineLimit(nil)
            .multilineTextAlignment(.leading)
    }

    var body: some View {
        Link(destination: URL(string: "com.konradgnat.luminalog://mirror/" + (entry.echo?.id ?? ""))!) {
            VStack(alignment: .leading, spacing: 3) {
                Label("Daily Mirror", systemImage: "sun.max.fill")
                    .font(.caption2.bold()).foregroundStyle(.orange)
                // Measure each size at its full wrapped height before accepting it.
                ViewThatFits(in: .vertical) {
                    reflection(16).fixedSize(horizontal: false, vertical: true)
                    reflection(15).fixedSize(horizontal: false, vertical: true)
                    reflection(14).fixedSize(horizontal: false, vertical: true)
                    reflection(13).fixedSize(horizontal: false, vertical: true)
                    reflection(12).minimumScaleFactor(0.9)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
    }
}

private struct ReflectionPager: View {
    let entry: Moment

    var body: some View {
        HStack(spacing: 0) {
            arrow(-1)
            Text("\(entry.index + 1)/\(entry.echoes.count)")
                .font(.caption2.monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
            arrow(1)
        }
    }

    private func arrow(_ step: Int) -> some View {
        let count = entry.echoes.count
        let next = (entry.index + step + count) % count
        return Button(intent: PageMirrorIntent(target: entry.echoes[next].id)) {
            Image(systemName: step < 0 ? "chevron.left" : "chevron.right")
                .font(.caption2.bold()).frame(width: 30, height: 22)
                .background(.white.opacity(0.12), in: Capsule())
                .frame(width: 40, height: 34)
                .contentShape(Rectangle())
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
                VStack(spacing: 0) {
                    Link(destination: URL(string: entry.mode == .map
                         ? "com.konradgnat.luminalog://map" : "com.konradgnat.luminalog://constellation")!) {
                        VStack(spacing: 2) {
                            if entry.mode == .map {
                                if let data = entry.snapshot?.mapPNG, let image = UIImage(data: data) {
                                    Image(uiImage: image).resizable().scaledToFit()
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                } else {
                                    Image(systemName: "map").font(.largeTitle).foregroundStyle(.orange)
                                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                                }
                            } else {
                                Sky(snapshot: entry.snapshot)
                            }
                            Text(entry.mode.rawValue).font(.caption2.weight(.medium)).lineLimit(1)
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }.accessibilityLabel(entry.mode == .map ? "Open journal map" : "Open 3D constellation")
                    if entry.echoes.count > 1 {
                        ReflectionPager(entry: entry)
                    }
                }
                .frame(width: 106)
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 10)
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
        .contentMarginsDisabled()
    }
}
