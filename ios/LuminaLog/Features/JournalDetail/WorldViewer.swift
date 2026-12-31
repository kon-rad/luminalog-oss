#if os(visionOS)
import SwiftUI
import RealityKit
import ARKit

struct WorldViewer: View {
    let kind: WorldKind
    let bytes: Data
    let leave: () -> Void
    @State private var failed = false
    @State private var sphere = Entity()

    var body: some View {
        RealityView { content, attachments in
            if let exit = attachments.entity(for: "exit") {
                exit.position = [0, 1.05, -1.15]
                content.add(exit)
            }
            do {
                switch kind {
                case .panorama:
                    let image = try WorldGeometry.decode(bytes, limit: 2048)
                    var material = try Self.material(image)
                    material.faceCulling = .none
                    let globe = ModelEntity(mesh: try Self.globe(), materials: [material])
                    sphere.addChild(globe)
                    sphere.position = [0, 1.5, 0]
                    content.add(sphere)
                case .splat:
                    let cloud = try Self.cloud(bytes)
                    cloud.position = [0, 1.5, 0]
                    content.add(cloud)
                }
            } catch { failed = true }
        } attachments: {
            Attachment(id: "exit") {
                VStack {
                    if failed { Text("World unavailable. Leave and try again.") }
                    Button("Leave world", systemImage: "xmark", action: leave)
                }.padding().glassBackgroundEffect()
            }
        }
        .task {
            guard kind == .panorama else { return }
            let session = ARKitSession()
            let tracking = WorldTrackingProvider()
            defer { session.stop() }
            do {
                try await session.run([tracking])
                while !Task.isCancelled {
                    if let pose = tracking.queryDeviceAnchor(atTimestamp: CACurrentMediaTime()) {
                        let p = pose.originFromAnchorTransform.columns.3
                        sphere.position = [p.x,p.y,p.z]
                    }
                    try await Task.sleep(for: .milliseconds(11))
                }
            } catch is CancellationError {} catch { failed = true }
        }
    }

    private static func material(_ image: CGImage) throws -> UnlitMaterial {
        let texture = try TextureResource.generate(from: image, options: .init(semantic: .color, mipmapsMode: .none))
        var material = UnlitMaterial()
        material.color = .init(texture: .init(texture))
        return material
    }

    private static func mesh(_ vertices: [SIMD3<Float>], _ uv: [SIMD2<Float>], _ indices: [UInt32]) throws -> MeshResource {
        var d = MeshDescriptor()
        d.positions = .init(vertices)
        d.textureCoordinates = .init(uv)
        d.primitives = .triangles(indices)
        return try MeshResource.generate(from: [d])
    }

    private static func globe() throws -> MeshResource {
        var points = [SIMD3<Float>](), uv = [SIMD2<Float>](), triangles = [UInt32]()
        for y in 0...96 {
            let v = Float(y)/96, lat = (.pi * (v-0.5))
            for x in 0...192 {
                let u = Float(x)/192, lon = 2 * Float.pi * (u-0.5)
                points.append(8 * SIMD3(sin(lon)*cos(lat),sin(lat),-cos(lon)*cos(lat)))
                uv.append([u,v])
                if x < 192 && y < 96 {
                    let i = UInt32(y*193+x)
                    triangles += [i,i+1,i+193,i+193,i+1,i+194]
                }
            }
        }
        return try mesh(points,uv,triangles)
    }

    // Batch the fixed-orientation, axially aligned Gaussian kernels into a
    // single textured mesh. The samples stay world-anchored in both eyes.
    private static func cloud(_ data: Data) throws -> ModelEntity {
        let count = data.count/32
        guard count > 0, count <= 192*192, data.count == count*32 else { throw WorldFailure.invalid }
        let tile = 12, stride = 192*tile, height = ((count+191)/192)*tile
        var atlas = [UInt8](repeating: 0, count: stride*height*4)
        var points = [SIMD3<Float>](), uv = [SIMD2<Float>](), triangles = [UInt32]()
        let weights = (0..<(tile*tile)).map { i -> Double in
            let x = (Double(i%tile)-5.5)/2, y = (Double(i/tile)-5.5)/2
            return exp(-0.5*(x*x+y*y))
        }
        try data.withUnsafeBytes { (ptr: UnsafeRawBufferPointer) in
            for n in 0..<count {
                let offset = n*32, col = n%192*tile, row = n/192*tile
                func f(_ j: Int) -> Float { ptr.loadUnaligned(fromByteOffset: offset+j*4, as: Float.self) }
                let x = f(0), y = f(1), z = f(2), r = f(3)*3
                guard r > 0, r < 1, z < 0, abs(x)<10, abs(y)<10 else { throw WorldFailure.invalid }
                for j in 0..<(tile*tile) {
                    let dest = ((row+j/tile)*stride+col+j%tile)*4
                    for c in 0...3 { atlas[dest+c] = UInt8(Double(ptr[offset+24+c])*weights[j]) }
                }
                let u = Float(col)/Float(stride), v = 1-Float(row)/Float(height)
                let right = Float(col+tile)/Float(stride), bottom = 1-Float(row+tile)/Float(height)
                points += [[x-r,y-r,z],[x+r,y-r,z],[x+r,y+r,z],[x-r,y+r,z]]
                uv += [[u,bottom],[right,bottom],[right,v],[u,v]]
                let i = UInt32(n*4)
                triangles += [i,i+1,i+2,i,i+2,i+3]
            }
        }
        var m = try material(WorldGeometry.image(atlas, stride, height))
        m.blending = .transparent(opacity: .init(floatLiteral: 1.0))
        m.writesDepth = false
        return ModelEntity(mesh: try mesh(points,uv,triangles), materials: [m])
    }
}
#endif
