import SwiftUI
import Vision

/// Detect once on the approved still. Coordinates are normalized with a top-left origin.
struct CallMouth: Sendable {
    let center: CGPoint
    let width: CGFloat

    static func locate(_ image: CGImage) -> CallMouth? {
        let request = VNDetectFaceLandmarksRequest()
        do { try VNImageRequestHandler(cgImage: image).perform([request]) }
        catch { return nil }
        guard let faces = request.results, faces.count == 1, let face = faces.first,
              abs(face.yaw?.doubleValue ?? 0) < 0.55, abs(face.roll?.doubleValue ?? 0) < 0.35,
              let points = face.landmarks?.outerLips?.normalizedPoints,
              let low = points.map(\.x).min(), let high = points.map(\.x).max(),
              let top = points.map(\.y).max(), let bottom = points.map(\.y).min() else { return nil }
        let box = face.boundingBox
        let width = (high - low) * box.width
        guard width > 0.04, width < 0.6 else { return nil }
        return CallMouth(center: CGPoint(x: box.minX + (low + high) * box.width / 2,
                                        y: 1 - box.minY - (top + bottom) * box.height / 2), width: width)
    }
}

struct CallPortrait: View {
    let image: UIImage
    let level: CGFloat
    @State private var mouth: CallMouth?

    var body: some View {
        Image(uiImage: image).resizable().scaledToFill()
            .visualEffect { [mouth, level] content, proxy in
                let size = proxy.size
                let point = mouth?.center ?? .zero
                return content.distortionEffect(ShaderLibrary.callMouth(
                    .float2(point.x * size.width, point.y * size.height),
                    .float((mouth?.width ?? 0) * size.width), .float(min(1, max(0, level)))),
                    maxSampleOffset: CGSize(width: 12, height: 32), isEnabled: mouth != nil && level > 0)
            }
            .task(id: ObjectIdentifier(image)) {
                mouth = nil
                guard image.imageOrientation == .up, let cg = image.cgImage else { return }
                let result = await Task.detached(priority: .utility) { CallMouth.locate(cg) }.value
                if !Task.isCancelled { mouth = result }
            }
    }
}
