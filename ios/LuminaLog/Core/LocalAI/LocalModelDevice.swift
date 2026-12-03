import Foundation

struct LocalModelDevice: Sendable {
    let supportsInference: Bool
    let memoryBytes: UInt64

    static var current: Self {
        #if os(iOS) && !targetEnvironment(simulator) && arch(arm64)
        let supportsInference = true
        #else
        let supportsInference = false
        #endif
        return .init(supportsInference: supportsInference, memoryBytes: ProcessInfo.processInfo.physicalMemory)
    }

    // These are conservative physical-memory eligibility estimates. A voice call
    // also holds its speech and audio models in memory and benefits from lower latency.
    func inferenceIssue(for model: LocalModelDescriptor, workload: LocalModelWorkload) -> LocalModelError? {
        guard supportsInference else { return .deviceUnavailable }
        let minimum = workload == .voice ? model.minimumVoiceMemoryBytes : model.minimumTextMemoryBytes
        return memoryBytes < minimum ? .insufficientMemory : nil
    }

    func recommendedModel(in catalog: LocalModelCatalog, for workload: LocalModelWorkload) -> LocalModelDescriptor? {
        let eligible = catalog.models.filter { inferenceIssue(for: $0, workload: workload) == nil }
        switch workload {
        case .text: return eligible.max { $0.downloadBytes < $1.downloadBytes }
        case .voice: return eligible.min { $0.downloadBytes < $1.downloadBytes }
        }
    }
}

struct LocalModelEligibility: Equatable, Sendable {
    let inferenceIssue: LocalModelError?
    let downloadIssue: LocalModelError?
}
