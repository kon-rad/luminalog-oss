// Run from ios on macOS with an authorized landscape fixture:
// swiftc -O -D WORLD_TEST LuminaLog/Features/JournalDetail/World{Geometry,Panorama}.swift scripts/photo-worlds/Verify.swift -o /tmp/world-check
// /tmp/world-check input.jpg spherical-output.png
// Offline only. This verifier never makes a generation request.
import Foundation
import CryptoKit

@main
struct Verify {
    static func main() throws {
        guard CommandLine.arguments.count == 3 else { throw WorldFailure.invalid }
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try Data(contentsOf: URL(filePath: CommandLine.arguments[1]))
        let prediction = try Data(contentsOf: URL(filePath: CommandLine.arguments[2]))
        let cloud = try WorldGeometry.splat(WorldGeometry.decode(source, limit: 1024))
        precondition(!cloud.isEmpty && cloud.count.isMultiple(of: 32))
        let depths = stride(from: 8, to: cloud.count, by: 32).map { offset in
            cloud.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: Float.self) }
        }
        precondition(depths.min()! < depths.max()! && depths.max()! < 0)
        let pano = try WorldGeometry.panorama(prediction)
        let image = try WorldGeometry.decode(pano, limit: 2048)
        let w = image.width, h = image.height
        precondition(w == 2*h)
        let pixels = try WorldGeometry.pixels(image, w, h)
        for y in 0..<h {
            for c in 0..<3 {
                let first = 4*y*w+c
                precondition(pixels[first] == pixels[first+4*(w-1)])
                if y == 0 || y == h-1 {
                    for x in 0..<w { precondition(pixels[first] == pixels[first+4*x]) }
                }
            }
        }
        let key = SymmetricKey(size: .bits256)
        for (kind, bytes) in [(WorldKind.splat, cloud), (.panorama, pano)] {
            func store(_ owner: String, _ entry: String, _ photo: String) throws -> WorldStore {
                try WorldStore(root: root, key: key, owner: owner, entry: entry, photo: photo, kind: kind)
            }
            let original = try store("A", "1", "photo")
            try original.save(bytes)
            let reopened = try store("A", "1", "photo").load()
            precondition(reopened == bytes)
            for other in try [store("B", "1", "photo"), store("A", "2", "photo"), store("A", "1", "other")] {
                try FileManager.default.copyItem(at: original.url, to: other.url)
                precondition((try? other.load()) == nil)
            }
        }
        print("Passed", depths.count, "splats, seam, poles, reopening and owner/entry/photo isolation")
    }
}
