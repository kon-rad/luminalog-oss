import Foundation

struct MirrorSnapshot: Codable {
    enum Visualization: String, Codable, CaseIterable {
        case map = "Map"
        case constellation = "Constellation"
    }

    // Older snapshots contain the original constellation only.
    var visualization: Visualization? = nil
    var mapPNG: Data? = nil
    var emptyMessage: String? = nil
    static let group = "group.com.konradgnat.luminalog"
    static var selectedID: String? {
        get { UserDefaults(suiteName: group)?.string(forKey: "mirrorPage") }
        set { UserDefaults(suiteName: group)?.set(newValue, forKey: "mirrorPage") }
    }
    static let kind = "ArgoDailyMirror"
    static var file: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?
            .appendingPathComponent("Library/Caches/ArgoDailyMirror")
    }

    struct Echo: Codable {
        let date: Date
        let id: String
        let text: String
    }

    let expires: Date
    let echoes: [Echo]
    let stars: [SIMD3<Double>]
    let edges: [SIMD2<Int>]

    static func read() -> MirrorSnapshot? {
        guard let file, let data = try? Data(contentsOf: file),
              let snapshot = try? JSONDecoder().decode(Self.self, from: data),
              snapshot.expires > Date() else { return nil }
        return snapshot
    }
}
