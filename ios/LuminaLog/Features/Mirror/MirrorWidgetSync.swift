import Foundation
import WidgetKit
import simd

@MainActor
enum MirrorWidgetSync {
    static let preference = "dailyMirrorWidgetOwner"
    static let visualizationKey = "dailyMirrorWidgetVisualization"
    private static var generation = 0
    private static var lastGraph: Date?

    static func clear() {
        generation += 1
        lastGraph = nil
        UserDefaults.standard.removeObject(forKey: preference)
        if let file = MirrorSnapshot.file { try? FileManager.default.removeItem(at: file) }
        WidgetCenter.shared.reloadTimelines(ofKind: MirrorSnapshot.kind)
    }

    // Publish the actual Home projection on refresh, even between periodic widget reads.
    static func homeDidLoad(_ map: HomeMap, session: VaultSession) {
        guard !session.disposed, UserDefaults.standard.string(forKey: preference) == session.uid,
              UserDefaults.standard.string(forKey: visualizationKey) == MirrorSnapshot.Visualization.map.rawValue,
              let file = MirrorSnapshot.file, let previous = MirrorSnapshot.read(),
              previous.visualization == .map else { return }
        let snapshot = MirrorSnapshot(visualization: .map, personaIndices: map.personas.sorted(),
                                      referenceCount: map.directEdges.count, pageGroup: previous.pageGroup,
                                      expires: previous.expires, echoes: previous.echoes,
                                      stars: map.points, edges: map.directEdges + map.similarityEdges)
        do {
            try JSONEncoder().encode(snapshot).write(to: file, options: [.atomic, .completeFileProtection])
            lastGraph = Date()
            WidgetCenter.shared.reloadTimelines(ofKind: MirrorSnapshot.kind)
        } catch { lastGraph = nil }
    }

    static func refresh(_ services: AppServices, profile: UserProfile?) async {
        guard let uid = services.auth.currentUserId,
              UserDefaults.standard.string(forKey: preference) == uid,
              let file = MirrorSnapshot.file else { return }
        generation += 1
        let token = generation
        let zone = TimeZone(identifier: profile?.timezone ?? "") ?? .current
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let now = Date()
        guard let expiry = calendar.dateInterval(of: .day, for: now)?.end else { return }
        let key = EncouragementCoordinator.dateKey(now, timezone: zone)
        let enabled = UserDefaults.standard.object(forKey: EncouragementPrefs.enabledKey) as? Bool
            ?? EncouragementPrefs.defaultEnabled
        let batch = enabled ? try? await services.encouragements.messages(forDateKey: key) : []
        let echoes = batch.map { messages in
            EncouragementSlot.all.compactMap { slot -> MirrorSnapshot.Echo? in
                let id = EncouragementIds.documentId(dateKey: key, timeOfDay: slot.timeOfDay)
                guard let message = messages.first(where: { $0.id == id && $0.timeOfDay == slot.timeOfDay }),
                      !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      let date = calendar.date(bySettingHour: slot.hour, minute: slot.minute, second: 0, of: now)
                else { return nil }
                return .init(date: date, id: id, text: String(message.text.prefix(220)))
            }
        }
        let previous = MirrorSnapshot.read()
        let sameDay = previous?.expires == expiry
        let pageGroup = (sameDay ? previous?.pageGroup : nil) ?? UUID().uuidString
        let mode = UserDefaults.standard.string(forKey: visualizationKey)
            .flatMap(MirrorSnapshot.Visualization.init(rawValue:)) ?? .constellation
        let cached = (previous?.visualization ?? .constellation) == mode ? previous : nil
        func publish(_ points: [SIMD3<Double>], _ edges: [SIMD2<Int>],
                     personas: [Int]? = nil, references: Int? = nil) {
            guard token == generation, services.auth.currentUserId == uid, !Task.isCancelled else { return }
            let snapshot = MirrorSnapshot(visualization: mode, personaIndices: personas,
                                          referenceCount: references, pageGroup: pageGroup, expires: expiry,
                                          echoes: echoes ?? (sameDay ? previous?.echoes ?? [] : []),
                                          stars: points, edges: edges)
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(snapshot).write(to: file, options: [.atomic, .completeFileProtection])
                WidgetCenter.shared.reloadTimelines(ofKind: MirrorSnapshot.kind)
            } catch { lastGraph = nil }
        }
        guard token == generation, services.auth.currentUserId == uid else { return }
        if cached == nil { lastGraph = nil }
        publish(cached?.stars ?? [], cached?.edges ?? [],
                personas: cached?.personaIndices, references: cached?.referenceCount)
        if let lastGraph, now.timeIntervalSince(lastGraph) < 3600 { return }
        if mode == .map {
            let model = HomeMapModel()
            await model.load(router: services.vaultRouter, ai: services.ai, refresh: false, publishToWidget: false)
            guard token == generation, !Task.isCancelled, services.auth.currentUserId == uid,
                  let map = model.map else { return }
            if let lastGraph, lastGraph > now { return }
            lastGraph = now
            publish(map.points, map.directEdges + map.similarityEdges,
                    personas: map.personas.sorted(), references: map.directEdges.count)
            return
        }
        guard let graph = try? await services.ai.journalGraph(), token == generation else { return }
        let (points, edges) = await layout(graph)
        guard token == generation, !Task.isCancelled else { return }
        lastGraph = now
        publish(points, edges)
    }

    // Bounded force layout of the strongest similarity links. Only anonymous
    // positions and integer endpoint pairs cross the app group boundary.
    nonisolated private static func layout(_ graph: JournalGraph) async -> ([SIMD3<Double>], [SIMD2<Int>]) {
        let nodes = graph.nodes.sorted { $0.degree == $1.degree ? $0.id < $1.id : $0.degree > $1.degree }.prefix(72)
        let index = Dictionary(nodes.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        var edges = [SIMD2<Int>]()
        for link in graph.links.sorted(by: { $0.value > $1.value }) {
            guard let a = index[link.source], let b = index[link.target], a != b else { continue }
            edges.append(.init(a, b))
            if edges.count == 120 { break }
        }
        var points = nodes.indices.map { i -> SIMD3<Double> in
            let angle = Double(i) * 2.399963
            let z = 1 - (2 * Double(i) + 1) / Double(nodes.count)
            let r = sqrt(1 - z*z)
            return .init(r * cos(angle), r * sin(angle), z)
        }
        if points.count == 1 { return ([.zero], []) }
        for _ in 0..<48 {
            var force = points.map { $0 * -0.035 }
            for i in points.indices {
                for j in 0..<i {
                    let d = points[i] - points[j]
                    let push = d * (0.002 / (0.01 + simd_length_squared(d)))
                    force[i] += push
                    force[j] -= push
                }
            }
            for edge in edges {
                let pull = (points[edge.x] - points[edge.y]) * 0.07
                force[edge.x] -= pull
                force[edge.y] += pull
            }
            for i in points.indices { points[i] += force[i] / max(1, simd_length(force[i]) * 8) }
        }
        let radius = max(0.001, points.map { simd_length($0) }.max() ?? 1)
        return (points.map { $0 / radius }, edges)
    }
}
