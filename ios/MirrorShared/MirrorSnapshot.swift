import Foundation

struct MirrorSnapshot: Codable {
    enum Visualization: String, Codable, CaseIterable {
        case map = "Map"
        case constellation = "Constellation"
    }

    // Older snapshots contain the original constellation only.
    var visualization: Visualization? = nil
    var personaIndices: [Int]? = nil
    var referenceCount: Int? = nil
    var pageGroup: String? = nil
    static let kind = "ArgoDailyMirror"
    static var file: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.konradgnat.luminalog")?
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
