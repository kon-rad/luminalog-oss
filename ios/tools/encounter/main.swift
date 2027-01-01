// swiftc LuminaLog/Features/Constellation/EncounterPose.swift tools/encounter/main.swift -o /tmp/test-encounter
import Foundation

func sample(_ time: Float, _ level: Float, reduced: Bool = false) -> EncounterPose {
    EncounterPose(.warm, seconds: time, assistantLevel: level, viewer: [4, -4, 0], reduced: reduced)
}
let poses = EncounterPose.Expression.allCases.map {
    EncounterPose($0, seconds: 0, assistantLevel: 0, viewer: [0, 0, 2], reduced: false)
}
precondition(Set(poses.map(\.brow)).count == 5)
precondition(sample(2.8, 0).lids < 0.05 && sample(3, 0).lids == 1)
precondition(sample(0, 2).jaw == 0.016 && sample(0, -1).jaw == 0)
precondition(sample(0, 0.25).jaw == 0.008 && sample(0, 0).jaw == 0)
precondition(sample(1, 0).yaw == 0.62 && sample(1, 0).pitch == 0.32)
let still = sample(2.8, 1, reduced: true)
precondition(still.yaw == 0 && still.pitch == 0 && still.lids == 1 && still.jaw > 0)
print("PASS five poses, blink, speech and silence, gaze limits and Reduce Motion")
