#if os(visionOS)
import ARKit
import RealityKit
import SwiftUI

/// Original Argo figure. All parts share one mesh and stay in the mixed space's
/// floor coordinate system. Only the head follows the viewer.
@MainActor
final class StandingCompanion {
    let root = Entity()
    private let head = Entity()
    private let sphere = MeshResource.generateSphere(radius: 1)
    private var eyes = [Entity]()
    private var brows = [Entity]()
    private var lips = [Entity]()
    private let mouth = Entity()
    private var target = SIMD3<Float>(0, 1.6, 0)

    // Keep the figure beside the call window. The viewer can move that
    // window and choose the centre position without restarting the call.
    func place(at angle: Float) {
        root.position = [2.25 * sin(angle), 0, -2.25 * cos(angle)]
        root.orientation = simd_quatf(angle: -angle, axis: [0, 1, 0])
    }

    init() {
        place(at: -0.59)
        root.addChild(head)
        head.position.y = 1.59
        let skin = UIColor(red: 0.73, green: 0.45, blue: 0.32, alpha: 1)
        let ink = UIColor(red: 0.08, green: 0.07, blue: 0.12, alpha: 1)
        let coat = UIColor(red: 0.04, green: 0.36, blue: 0.37, alpha: 1)
        let gold = UIColor(red: 1, green: 0.72, blue: 0.32, alpha: 1)
        let slate = UIColor(red: 0.16, green: 0.19, blue: 0.26, alpha: 1)

        @discardableResult
        func part(_ parent: Entity, _ color: UIColor, _ position: SIMD3<Float>,
                  _ radius: SIMD3<Float>, _ angle: Float = 0) -> Entity {
            let item = ModelEntity(mesh: sphere, materials: [
                SimpleMaterial(color: color, roughness: 0.78, isMetallic: false)
            ])
            item.position = position
            item.scale = radius
            item.orientation = simd_quatf(angle: angle, axis: [0, 0, 1])
            parent.addChild(item)
            return item
        }

        part(root, slate, [0, 0.89, 0], [0.177, 0.15, 0.124])
        part(root, coat, [0, 1.135, 0], [0.188, 0.32, 0.134])
        part(root, coat, [0, 1.35, 0], [0.225, 0.118, 0.123])
        part(root, skin, [0, 1.47, 0], [0.063, 0.115, 0.063])
        part(root, ink, [0, 1.415, 0], [0.12, 0.057, 0.115])
        part(root, gold, [-0.09, 1.34, 0.111], [0.018, 0.018, 0.006])
        part(head, skin, [0, 0, 0], [0.099, 0.129, 0.104])
        part(head, ink, [0, 0.046, -0.033], [0.112, 0.108, 0.107])
        part(head, ink, [0, 0.133, -0.087], [0.072, 0.066, 0.065])
        part(head, ink, [-0.029, 0.092, 0.047], [0.081, 0.042, 0.055], 0.38)
        part(head, skin, [0, -0.015, 0.102], [0.013, 0.021, 0.014])
        head.addChild(mouth)
        mouth.position = [0, -0.047, 0.097]
        part(mouth, ink, .zero, [0.023, 0.002, 0.003])
        for s: Float in [-1, 1] {
            let z: Float = s * 0.035
            part(root, slate, [s * 0.092, 0.655, z], [0.09, 0.257, 0.095], s * 0.05)
            part(root, slate, [s * 0.109, 0.27, z], [0.069, 0.239, 0.073], s * 0.03)
            part(root, ink, [s * 0.116, 0.063, z + 0.036], [0.075, 0.063, 0.135])
            part(root, coat, [s * 0.204, 1.223, 0], [0.072, 0.202, 0.078], s * 0.14)
            part(root, coat, [s * 0.244, 0.964, 0.026], [0.059, 0.174, 0.065], s * 0.12)
            part(root, skin, [s * 0.263, 0.762, 0.049], [0.034, 0.085, 0.047])
            part(root, skin, [s * 0.244, 0.778, 0.092], [0.017, 0.04, 0.016], -s * 0.3)
            part(head, skin, [s * 0.097, -0.008, 0], [0.018, 0.031, 0.02])
            part(head, gold, [s * 0.102, -0.036, 0.009], [0.007, 0.011, 0.007])
            let eye = Entity()
            eye.position = [s * 0.036, 0.008, 0.096]
            head.addChild(eye)
            eyes.append(eye)
            part(eye, .white, .zero, [0.019, 0.01, 0.007])
            part(eye, ink, [-s * 0.002, 0, 0.006], [0.008, 0.009, 0.004])
            part(eye, .white, [-0.003, 0.003, 0.01], SIMD3(repeating: 0.002))
            brows.append(part(head, ink, [s * 0.035, 0.033, 0.095], [0.021, 0.004, 0.005]))
            lips.append(part(head, ink, [s * 0.019, -0.047, 0.095], [0.012, 0.002, 0.003]))
        }
    }

    func animate(_ model: VoiceCallViewModel, reduced: Bool) async {
        let session = ARKitSession()
        let tracking = WorldTrackingProvider()
        defer { session.stop() }
        if !reduced && WorldTrackingProvider.isSupported {
            try? await session.run([tracking])
        }
        let start = CACurrentMediaTime()
        while !Task.isCancelled {
            let now = CACurrentMediaTime()
            if tracking.state == .running, let anchor = tracking.queryDeviceAnchor(atTimestamp: now),
               anchor.isTracked {
                let p = anchor.originFromAnchorTransform.columns.3
                target += (SIMD3(p.x, p.y, p.z) - target) * 0.13
            }
            let expression: EncounterPose.Expression
            switch model.speakingState {
            case .listening: expression = .calm
            case .userSpeaking: expression = .attentive
            case .thinking: expression = .focused
            case .searchingWeb: expression = .curious
            case .assistantSpeaking: expression = .warm
            }
            let level = model.activeWaveformSource == .assistant && model.speakingState == .assistantSpeaking
                ? Float(model.audioLevel) : 0
            let pose = EncounterPose(expression, seconds: Float(now - start), assistantLevel: level,
                                     viewer: root.orientation.inverse.act(target - root.position) - head.position, reduced: reduced)
            head.orientation = simd_quatf(angle: pose.yaw, axis: [0, 1, 0])
                * simd_quatf(angle: pose.pitch, axis: [1, 0, 0])
            mouth.scale.y = 1 + pose.jaw / 0.004
            mouth.position.y = -0.047 - pose.jaw / 2
            for i in eyes.indices {
                let side: Float = i == 0 ? -1 : 1
                eyes[i].scale.y = pose.lids
                brows[i].position.y = 0.033 + pose.brow
                brows[i].orientation = simd_quatf(angle: side * pose.tilt, axis: [0, 0, 1])
                lips[i].position.y = -0.047 + pose.smile / 2
                lips[i].orientation = simd_quatf(angle: side * pose.smile * 60, axis: [0, 0, 1])
            }
            do { try await Task.sleep(for: .milliseconds(33)) } catch { return }
        }
    }
}
#endif
