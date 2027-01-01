import Foundation

/// Metres and radians. No transcript, microphone samples or persistent pose history.
struct EncounterPose {
    enum Expression: CaseIterable { case calm, warm, attentive, curious, focused }
    let brow, tilt, smile, lids, jaw, yaw, pitch: Float

    init(_ expression: Expression, seconds t: Float, assistantLevel: Float,
         viewer: SIMD3<Float>, reduced: Bool) {
        switch expression {
        case .calm:      (brow, tilt, smile) = (0, 0, 0)
        case .warm:      (brow, tilt, smile) = (0.002, 0.07, 0.005)
        case .attentive: (brow, tilt, smile) = (0.004, -0.16, 0.001)
        case .curious:   (brow, tilt, smile) = (0.007, 0.18, 0)
        case .focused:   (brow, tilt, smile) = (-0.003, 0.22, -0.002)
        }
        let cycle = t.truncatingRemainder(dividingBy: 11)
        let nearest = min(abs(cycle - 2.8), abs(cycle - 7.6), abs(cycle - 10.1))
        lids = reduced ? 1 : min(1, max(0.04, nearest / 0.095))
        jaw = 0.016 * sqrt(min(1, max(0, assistantLevel)))
        let forward = max(0.1, viewer.z)
        yaw = reduced ? 0 : min(0.62, max(-0.62, atan2(viewer.x, forward) + 0.025 * sin(t * 1.7)))
        pitch = reduced ? 0 : min(0.32, max(-0.32, -atan2(viewer.y, forward)))
    }
}
