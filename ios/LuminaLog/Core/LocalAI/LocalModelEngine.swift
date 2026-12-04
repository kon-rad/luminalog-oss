import Foundation

enum LocalChatRole: String, Sendable {
    case system, user, assistant
}

struct LocalChatMessage: Equatable, Sendable {
    let role: LocalChatRole
    let content: String
    var isBackground = false
}

typealias FittedPromptHandler = @Sendable ([LocalChatMessage]) async throws -> Void

protocol LocalTextGenerating: Sendable {
    func generate(
        modelID: String, messages: [LocalChatMessage], maximumTokens: Int
    ) async throws -> AsyncThrowingStream<String, Error>

    func generate(
        modelID: String, messages: [LocalChatMessage], maximumTokens: Int, workload: LocalModelWorkload
    ) async throws -> AsyncThrowingStream<String, Error>

    func generate(
        modelID: String, messages: [LocalChatMessage], maximumTokens: Int, workload: LocalModelWorkload,
        onFittedPrompt: @escaping FittedPromptHandler
    ) async throws -> AsyncThrowingStream<String, Error>

    func waitForCancelledGeneration() async
    func cancelAndUnload() async
}

extension LocalTextGenerating {
    func generate(
        modelID: String, messages: [LocalChatMessage], maximumTokens: Int, workload: LocalModelWorkload,
        onFittedPrompt: @escaping FittedPromptHandler
    ) async throws -> AsyncThrowingStream<String, Error> {
        let stream = try await generate(modelID: modelID, messages: messages, maximumTokens: maximumTokens, workload: workload)
        try await onFittedPrompt(messages)
        return stream
    }

    func waitForCancelledGeneration() async {}

    func generate(
        modelID: String, messages: [LocalChatMessage], maximumTokens: Int, workload: LocalModelWorkload
    ) async throws -> AsyncThrowingStream<String, Error> {
        try await generate(modelID: modelID, messages: messages, maximumTokens: maximumTokens)
    }
}

protocol LocalModelBackend: Sendable {
    func load(from directory: URL) async throws -> any LocalModelContainer
    func releaseCache() async
}

protocol LocalModelContainer: Sendable {
    func inputTokenCount(for messages: [LocalChatMessage]) async throws -> Int
    func makeSession(maximumTokens: Int) async throws -> any LocalModelSession
}

protocol LocalModelSession: Sendable {
    func stream(messages: [LocalChatMessage]) async throws -> AsyncThrowingStream<String, Error>
    func synchronize() async
}

actor LocalModelEngine: LocalTextGenerating {
    private let catalog: LocalModelCatalog
    private let assets: any LocalModelAssetProviding
    private let backend: any LocalModelBackend
    private let device: LocalModelDevice
    private var resident: (modelID: String, container: any LocalModelContainer)?
    private var active: (id: UUID, task: Task<Void, Never>)?
    private var unloading: Task<Void, Never>?
    private var output: [UUID: Output] = [:]

    private struct Output {
        var pendingText = ""
        var completion: Result<Void, Error>?
        var waitingConsumer: CheckedContinuation<String?, Error>?
    }

    init(
        catalog: LocalModelCatalog = .curated,
        assets: any LocalModelAssetProviding,
        backend: any LocalModelBackend,
        device: LocalModelDevice = .current
    ) {
        self.catalog = catalog
        self.assets = assets
        self.backend = backend
        self.device = device
    }

    func generate(
        modelID: String, messages: [LocalChatMessage], maximumTokens: Int
    ) async throws -> AsyncThrowingStream<String, Error> {
        try startGeneration(modelID: modelID, messages: messages, maximumTokens: maximumTokens, workload: .text)
    }

    func generate(
        modelID: String, messages: [LocalChatMessage], maximumTokens: Int, workload: LocalModelWorkload
    ) async throws -> AsyncThrowingStream<String, Error> {
        try startGeneration(modelID: modelID, messages: messages, maximumTokens: maximumTokens, workload: workload)
    }

    func generate(
        modelID: String, messages: [LocalChatMessage], maximumTokens: Int, workload: LocalModelWorkload,
        onFittedPrompt: @escaping FittedPromptHandler
    ) async throws -> AsyncThrowingStream<String, Error> {
        try startGeneration(modelID: modelID, messages: messages, maximumTokens: maximumTokens,
                            workload: workload, onFittedPrompt: onFittedPrompt)
    }

    private func startGeneration(
        modelID: String, messages: [LocalChatMessage], maximumTokens: Int, workload: LocalModelWorkload,
        onFittedPrompt: FittedPromptHandler? = nil
    ) throws -> AsyncThrowingStream<String, Error> {
        let model = try catalog.model(id: modelID)
        guard active == nil, unloading == nil else { throw LocalModelError.engineBusy }
        guard maximumTokens > 0 else { throw LocalModelError.invalidTokenBudget }
        guard messages.contains(where: { $0.role == .user }) else { throw LocalModelError.invalidMessages }
        if let issue = device.inferenceIssue(for: model, workload: workload) { throw issue }
        try Task.checkCancellation()

        let id = UUID()
        output[id] = Output()
        let task = Task {
            await run(
                id: id, modelID: modelID, messages: messages,
                contextLimit: workload.maximumContextTokens,
                outputLimit: min(maximumTokens, workload.maximumOutputTokens), onFittedPrompt: onFittedPrompt
            )
        }
        // Reserve ownership without awaiting asset lookup or model loading.
        active = (id, task)
        let lease = LocalGenerationLease(engine: self, id: id)
        return AsyncThrowingStream(unfolding: { try await lease.next() })
    }

    /// A consumer may finish cancelling before MLX has drained its GPU work.
    /// Never wait on (or preempt) a different, live conversation.
    func waitForCancelledGeneration() async {
        if let task = active?.task, task.isCancelled { await task.value }
    }

    func cancelAndUnload() async {
        if let unloading {
            await unloading.value
            return
        }
        // Invalidate unread tokens even from streams that already completed.
        // AsyncThrowingStream's continuation buffering cannot discard them.
        let cancelled = output.values
        output.removeAll()
        for entry in cancelled {
            entry.waitingConsumer?.resume(throwing: CancellationError())
        }
        let generation = active?.task
        generation?.cancel()
        let task = Task {
            await generation?.value
            if resident != nil {
                resident = nil
                await backend.releaseCache()
            }
            unloading = nil
        }
        unloading = task
        await task.value
    }

    private func run(
        id: UUID, modelID: String, messages: [LocalChatMessage], contextLimit: Int, outputLimit: Int,
        onFittedPrompt: FittedPromptHandler?
    ) async {
        let result: Result<Void, Error>
        var session: (any LocalModelSession)?
        do {
            try Task.checkCancellation()
            let model = try await load(modelID: modelID)
            let bounded = try await fittingMessages(messages, in: model, inputLimit: contextLimit - outputLimit)
            try Task.checkCancellation()
            let activeSession = try await model.makeSession(maximumTokens: outputLimit)
            session = activeSession
            try Task.checkCancellation()
            let stream = try await activeSession.stream(messages: bounded)
            try await onFittedPrompt?(bounded)
            for try await token in stream {
                try Task.checkCancellation()
                emit(token, for: id)
            }
            try Task.checkCancellation()
            result = .success(())
        } catch is CancellationError {
            result = .failure(CancellationError())
        } catch {
            result = .failure(error as? LocalModelError ?? .generationFailed)
        }

        await session?.synchronize()
        // Do not share or unload a container while the stream's MLX work can
        // still hold the GPU, even if its Swift consumer has already stopped.
        active = nil
        complete(id: id, result: result)
    }

    private func load(modelID: String) async throws -> any LocalModelContainer {
        guard let directory = try await assets.installedDirectory(modelID: modelID) else {
            throw LocalModelError.notInstalled
        }
        try Task.checkCancellation()
        if let resident, resident.modelID == modelID { return resident.container }
        if resident != nil {
            resident = nil
            await backend.releaseCache()
        }

        do {
            let container = try await backend.load(from: directory)
            resident = (modelID, container)
            try Task.checkCancellation()
            return container
        } catch {
            await backend.releaseCache()
            try Task.checkCancellation()
            throw LocalModelError.modelLoadFailed
        }
    }

    private func fittingMessages(
        _ messages: [LocalChatMessage], in model: any LocalModelContainer, inputLimit: Int
    ) async throws -> [LocalChatMessage] {
        // Preserve the instruction block and the latest user turn. Trim older
        // turns at user boundaries so an assistant response never starts the history.
        let instructions = Array(messages.prefix { $0.role == .system })
        let conversation = messages.dropFirst(instructions.count)
        let recentTurnStarts = Array(conversation.indices.reversed().lazy
            .filter { conversation[$0].role == .user }
            .prefix(64))
        // Search lengths of recent history. Every accepted candidate has been
        // measured with the actual template, including its instructions.
        var lower = 1
        var upper = recentTurnStarts.count
        var best: [LocalChatMessage]?
        while lower <= upper {
            try Task.checkCancellation()
            let turns = lower + (upper - lower) / 2
            let start = recentTurnStarts[turns - 1]
            // Keep the current retrieval as user-level reference data when older
            // turns are trimmed. The last user message stays the actual utterance.
            var candidate = instructions
            if start != conversation.startIndex, let reference = conversation.first, reference.isBackground {
                candidate.append(reference)
            }
            candidate += conversation[start...]
            if try await model.inputTokenCount(for: candidate) <= inputLimit {
                best = candidate
                lower = turns + 1
            } else {
                upper = turns - 1
            }
        }
        guard let best else { throw LocalModelError.contextTooLong }
        return best
    }

    private func emit(_ text: String, for id: UUID) {
        guard !text.isEmpty, var entry = output[id] else { return }
        if let waiter = entry.waitingConsumer {
            entry.waitingConsumer = nil
            output[id] = entry
            waiter.resume(returning: text)
        } else {
            entry.pendingText += text
            output[id] = entry
        }
    }

    private func complete(id: UUID, result: Result<Void, Error>) {
        guard var entry = output[id] else { return }
        let waiter = entry.waitingConsumer
        entry.waitingConsumer = nil
        entry.completion = result
        output[id] = entry
        waiter?.resume(with: result.map { nil })
    }

    fileprivate func next(id: UUID) async throws -> String? {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let text: String? = try await withCheckedThrowingContinuation { waiter in
                guard var entry = output[id] else {
                    return waiter.resume(throwing: CancellationError())
                }
                if !entry.pendingText.isEmpty {
                    let text = entry.pendingText
                    entry.pendingText = ""
                    output[id] = entry
                    waiter.resume(returning: text)
                } else if let result = entry.completion {
                    waiter.resume(with: result.map { nil })
                } else if entry.waitingConsumer != nil {
                    waiter.resume(throwing: LocalModelError.engineBusy)
                } else {
                    entry.waitingConsumer = waiter
                    output[id] = entry
                }
            }
            try Task.checkCancellation()
            guard output[id] != nil else { throw CancellationError() }
            return text
        } onCancel: {
            Task { await self.cancel(id: id) }
        }
    }

    fileprivate func cancel(id: UUID) {
        output.removeValue(forKey: id)?.waitingConsumer?.resume(throwing: CancellationError())
        if active?.id == id { active?.task.cancel() }
    }
}

private final class LocalGenerationLease: Sendable {
    let engine: LocalModelEngine
    let id: UUID

    init(engine: LocalModelEngine, id: UUID) {
        self.engine = engine
        self.id = id
    }

    func next() async throws -> String? { try await engine.next(id: id) }

    deinit {
        let engine = engine
        let id = id
        Task { await engine.cancel(id: id) }
    }
}
