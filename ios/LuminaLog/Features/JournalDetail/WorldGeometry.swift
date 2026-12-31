#if os(visionOS) || WORLD_TEST
import Foundation
import Vision
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import CryptoKit

enum WorldKind: String { case splat, panorama }

struct WorldStore {
    let url: URL
    private let key: SymmetricKey

    init(root: URL, key: SymmetricKey, owner: String, entry: String, photo: String, kind: WorldKind) throws {
        let context = try JSONEncoder().encode(["photo-world-v1", owner, entry, photo, kind.rawValue])
        self.key = HKDF<SHA256>.deriveKey(inputKeyMaterial: key, info: context, outputByteCount: 32)
        let name = SHA256.hash(data: context).map { String(format: "%02x", $0) }.joined()
        url = root.appendingPathComponent(name)
    }

    func save(_ data: Data) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let box = try AES.GCM.seal(data, using: key)
        guard let bytes = box.combined else { throw WorldFailure.invalid }
        try bytes.write(to: url, options: [.atomic, .completeFileProtection])
    }

    func load() throws -> Data {
        try AES.GCM.open(AES.GCM.SealedBox(combined: Data(contentsOf: url)), using: key)
    }
}

enum WorldGeometry {
    static func decode(_ data: Data, limit: Int) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: limit
              ] as CFDictionary) else { throw WorldFailure.invalid }
        return image
    }

    static func encode(_ image: CGImage, as type: UTType) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)
        else { throw WorldFailure.invalid }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw WorldFailure.invalid }
        return data as Data
    }

    static func pixels(_ image: CGImage, _ w: Int, _ h: Int) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: w*h*4)
        try bytes.withUnsafeMutableBytes { ptr in
            guard let ctx = CGContext(data: ptr.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w*4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { throw WorldFailure.invalid }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return bytes
    }

    static func image(_ rgba: [UInt8], _ w: Int, _ h: Int) throws -> CGImage {
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: w*4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { throw WorldFailure.invalid }
        return image
    }

    // Feather opposite longitudes to their shared midpoint. Collapse each polar
    // cap to a single colour at the exact pole, where longitude is undefined.
    static func panorama(_ data: Data) throws -> Data {
        let source = try decode(data, limit: 2048)
        guard source.width > source.height else { throw WorldFailure.invalid }
        let w = 1536, h = w/2
        var p = try pixels(source, w, h)
        for y in 0..<h {
            for x in 0..<64 {
                let a = (y*w+x)*4, b = (y*w+w-1-x)*4
                let blend = (1 + cos(Double(x) * .pi/64)) / 4
                for c in 0..<3 {
                    let left = Double(p[a+c]), right = Double(p[b+c])
                    p[a+c] = UInt8((left + blend*(right-left)).rounded())
                    p[b+c] = UInt8((right + blend*(left-right)).rounded())
                }
            }
            let d = min(y, h-1-y)
            if d < 32 {
                let t = (1 - cos(Double(d) * .pi/32))/2
                for c in 0..<3 {
                    let base = y*w*4+c
                    var sum = 0
                    for x in 0..<w { sum += Int(p[base+x*4]) }
                    let mean = Double(sum)/Double(w)
                    for x in 0..<w {
                        let i = base+x*4
                        p[i] = UInt8((mean + t*(Double(p[i])-mean)).rounded())
                    }
                }
            }
        }
        return try encode(image(p, w, h), as: .png)
    }

    // Standard 32-byte .splat records: center XYZ, axis sigmas, RGBA, WXYZ.
    // Vision identifies foreground, not metric depth. A receding ground plane
    // and a nearer foreground give a conservative bas-relief interpretation.
    static func splat(_ source: CGImage) throws -> Data {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: source)
        try handler.perform([request])
        let scale = 192.0 / Double(max(source.width, source.height))
        let w = max(1, Int(Double(source.width)*scale)), h = max(1, Int(Double(source.height)*scale))
        let colors = try pixels(source, w, h)
        var mask = [UInt8](repeating: 0, count: colors.count)
        if let result = request.results?.first, !result.allInstances.isEmpty {
            let buffer = try result.generateScaledMaskForImage(forInstances: result.allInstances, from: handler)
            let ci = CIImage(cvPixelBuffer: buffer)
            if let cg = CIContext().createCGImage(ci, from: ci.extent) { mask = try pixels(cg, w, h) }
        }
        var records = [(Float, Data)]()
        let focal = Float(max(w,h)) * 0.81
        for y in 0..<h {
            for x in 0..<w {
                let i = (y*w+x)*4
                let ground = max(0, Float(y)/Float(h)-0.5)
                let depth = 2.6 - ground*1.3 - Float(mask[i])/255*0.48
                let pitch = depth/focal
                let px = (Float(x)+0.5-Float(w)/2)*pitch
                let py = (Float(h)/2-Float(y)-0.5)*pitch
                let sigma = pitch*0.85
                var row = [px,py,-depth,sigma,sigma,sigma*0.35].withUnsafeBytes { Data($0) }
                row.append(contentsOf: [colors[i],colors[i+1],colors[i+2],255,255,128,128,128])
                records.append((depth,row))
            }
        }
        var bytes = Data()
        for (_, row) in records.sorted(by: { $0.0 > $1.0 }) { bytes.append(row) }
        return bytes
    }
}
#endif
