import XCTest
@testable import LuminaLog

final class LocalModelRuntimeTests: XCTestCase {
    private let modelID = LocalModelCatalog.curated.models[0].id
    private let input = [LocalChatMessage(role: .user, content: "Latest")]

    func testUnknownAndMissingModelsAreRejectedBeforeLoad() async throws {
        let fixture = RuntimeFixture(installed: false)
        await assertError(.unknownModel) {
            try await fixture.engine.generate(modelID: "unlisted", messages: input, maximumTokens: 16)
        }
        let stream = try await fixture.engine.generate(modelID: modelID, messages: input, maximumTokens: 16)
        await assertError(.notInstalled) { try await stream.collect() }
        let loadCount = await fixture.backend.loadCount
        XCTAssertEqual(loadCount, 0)
    }

    func testTrimsCompleteOlderTurnsAndCapsOutputUsingTemplatedTokenCount() async throws {
        let fixture = RuntimeFixture()
        let prompt = [
            LocalChatMessage(role: .system, content: "Instructions"),
            .init(role: .user, content: "Old question"),
            .init(role: .assistant, content: "Old reply"),
            .init(role: .user, content: "Latest")
        ]
        let receipt = expectation(description: "Prompt details match the fitted request")
        await fixture.container.setOverflowMessage("Old question")
        let stream = try await fixture.engine.generate(
            modelID: modelID, messages: prompt, maximumTokens: .max, workload: .text
        ) { fitted in
            XCTAssertEqual(fitted, [prompt[0], prompt[3]])
            receipt.fulfill()
        }
        let result = try await stream.collect()
        let accepted = await fixture.container.acceptedMessages
        let outputBudget = await fixture.container.outputBudget
        XCTAssertEqual(result, "new")
        await fulfillment(of: [receipt], timeout: 1)
        XCTAssertEqual(accepted, [prompt[0], prompt[3]])
        XCTAssertEqual(outputBudget, LocalModelWorkload.text.maximumOutputTokens)
    }

    func testVoiceRetainsRetrievedFactsAndRawUtteranceWhenHistoryIsTrimmed() async throws {
        let fixture = RuntimeFixture()
        let system = LocalChatMessage(role: .system, content: "Journal companion")
        let reference = LocalChatMessage(role: .user, content: "Piano recital", isBackground: true)
        let latest = LocalChatMessage(role: .user, content: "What instrument did I play?")
        let prompt = [system, reference, .init(role: .user, content: "Old turn"),
                      .init(role: .assistant, content: "Old reply"), latest]
        await fixture.container.setOverflowMessage("Old turn")
        let stream = try await fixture.engine.generate(modelID: modelID, messages: prompt, maximumTokens: 128, workload: .voice)
        _ = try await stream.collect()
        let fitted = await fixture.container.acceptedMessages
        XCTAssertEqual(fitted, [system, reference, latest])
    }

    func testLatestUserMessageThatStillExceedsContextFailsVisibly() async throws {
        let fixture = RuntimeFixture()
        await fixture.container.setOverflowMessage("Latest")
        let stream = try await fixture.engine.generate(modelID: modelID, messages: input, maximumTokens: 16)
        await assertError(.contextTooLong) { try await stream.collect() }
        let outputBudget = await fixture.container.outputBudget
        XCTAssertNil(outputBudget)
    }

    func testLongTranscriptTokenizesOnlyABoundedRecentWindow() async throws {
        let fixture = RuntimeFixture()
        let instructions = LocalChatMessage(role: .system, content: "Instructions")
        let older = (0..<2_000).flatMap { turn in
            [
                LocalChatMessage(role: .user, content: "Question \(turn)"),
                .init(role: .assistant, content: "Reply \(turn)")
            ]
        }
        await fixture.container.setTokensPerMessage(350)
        let stream = try await fixture.engine.generate(
            modelID: modelID, messages: [instructions] + older + input, maximumTokens: 384
        )
        _ = try await stream.collect()
        let accepted = await fixture.container.acceptedMessages
        let work = await fixture.container.tokenizedMessages
        XCTAssertEqual(accepted, [instructions] + Array(older.suffix(8)) + input)
        XCTAssertLessThan(work, 300)
    }

    func testVoiceUsesItsOwnContextAndOutputBudget() async throws {
        let fixture = RuntimeFixture()
        let generator: any LocalTextGenerating = fixture.engine
        await fixture.container.setInputTokenCount(2_000)
        let voice = try await generator.generate(
            modelID: modelID, messages: input, maximumTokens: 384, workload: .voice
        )
        await assertError(.contextTooLong) { try await voice.collect() }

        let text = try await generator.generate(modelID: modelID, messages: input, maximumTokens: 128)
        let textResult = try await text.collect()
        XCTAssertEqual(textResult, "new")

        await fixture.container.setInputTokenCount(2_048 - 128)
        let smallerVoice = try await generator.generate(
            modelID: modelID, messages: input, maximumTokens: 384, workload: .voice
        )
        let voiceResult = try await smallerVoice.collect()
        let outputBudget = await fixture.container.outputBudget
        XCTAssertEqual(voiceResult, "new")
        XCTAssertEqual(outputBudget, 128)
    }

    func testCancellationKeepsOwnershipUntilCleanupAndDiscardsBufferedTokens() async throws {
        let fixture = RuntimeFixture()
        let loading = expectation(description: "load started")
        let cleaning = expectation(description: "session cleanup started")
        await fixture.backend.blockLoad(started: loading)
        await fixture.container.blockCleanup(started: cleaning)
        let old = try await fixture.engine.generate(modelID: modelID, messages: input, maximumTokens: 16)
        await fulfillment(of: [loading], timeout: 2)
        await assertError(.engineBusy) {
            try await fixture.engine.generate(modelID: modelID, messages: input, maximumTokens: 16)
        }
        await fixture.backend.resumeLoad()
        await fulfillment(of: [cleaning], timeout: 2)

        let cleanup = Task { await fixture.engine.cancelAndUnload() }
        await assertError(.engineBusy) {
            try await fixture.engine.generate(modelID: modelID, messages: input, maximumTokens: 16)
        }
        await fixture.container.resumeCleanup()
        await cleanup.value
        var iterator = old.makeAsyncIterator()
        do {
            while try await iterator.next() != nil {}
            XCTFail("The old stream should have been cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }


        let next = try await fixture.engine.generate(modelID: modelID, messages: input, maximumTokens: 16)
        let result = try await next.collect()
        XCTAssertEqual(result, "new")
        let loadCount = await fixture.backend.loadCount
        XCTAssertEqual(loadCount, 2)
    }

    func testConsumerTaskCancellationStopsTheEngineAndAllowsReuse() async throws {
        let fixture = RuntimeFixture()
        let streaming = expectation(description: "stream started")
        let cleaning = expectation(description: "cleanup started")
        await fixture.container.blockStream(started: streaming)
        await fixture.container.blockCleanup(started: cleaning)
        let old = try await fixture.engine.generate(modelID: modelID, messages: input, maximumTokens: 16)
        let consumer = Task { try await old.collect() }
        await fulfillment(of: [streaming], timeout: 2)
        consumer.cancel()
        do {
            _ = try await consumer.value
            XCTFail("The old stream should have been cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        await fulfillment(of: [cleaning], timeout: 2)
        await assertError(.engineBusy) {
            try await fixture.engine.generate(modelID: modelID, messages: input, maximumTokens: 16)
        }
        let drained = Task { await fixture.engine.waitForCancelledGeneration() }
        await fixture.container.resumeCleanup()
        await drained.value
        let next = try await fixture.engine.generate(modelID: modelID, messages: input, maximumTokens: 16)
        let result = try await next.collect()
        XCTAssertEqual(result, "new")
    }

    private func assertError<Value>(
        _ expected: LocalModelError, _ operation: () async throws -> Value
    ) async {
        do {
            _ = try await operation()
            XCTFail("Expected \(expected)")
        } catch {
            XCTAssertEqual(error as? LocalModelError, expected)
        }
    }
}

/// Drive the real token fitter and capture what its model container receives.
func fittedLocalVoicePrompt(_ messages: [LocalChatMessage]) async throws -> [LocalChatMessage] {
    let fixture = RuntimeFixture()
    let modelID = LocalModelCatalog.curated.models[0].id
    let stream = try await fixture.engine.generate(modelID: modelID, messages: messages, maximumTokens: 128, workload: .voice)
    _ = try await stream.collect()
    return await fixture.container.acceptedMessages
}

private struct RuntimeFixture {
    let backend: FixtureRuntimeBackend
    let container: FixtureRuntimeContainer
    let engine: LocalModelEngine

    init(installed: Bool = true) {
        container = .init()
        backend = .init(container: container)
        engine = LocalModelEngine(
            assets: FixtureAssets(installed: installed), backend: backend,
            device: .init(supportsInference: true, memoryBytes: .max)
        )
    }
}

private struct FixtureAssets: LocalModelAssetProviding {
    let installed: Bool

    func installedDirectory(modelID: String) async throws -> URL? {
        installed ? URL(fileURLWithPath: "/fixture/") : nil
    }
}

private actor FixtureRuntimeBackend: LocalModelBackend {
    let container: FixtureRuntimeContainer
    private(set) var loadCount = 0
    private var loading: XCTestExpectation?
    private var loader: CheckedContinuation<Void, Never>?

    init(container: FixtureRuntimeContainer) { self.container = container }

    func blockLoad(started: XCTestExpectation) { loading = started }
    func resumeLoad() { loader?.resume(); loader = nil }

    func load(from directory: URL) async throws -> any LocalModelContainer {
        loadCount += 1
        if let loading {
            self.loading = nil
            await withCheckedContinuation {
                loader = $0
                loading.fulfill()
            }
        }
        return container
    }

    func releaseCache() async {}
}

private actor FixtureRuntimeContainer: LocalModelContainer, LocalModelSession {
    private(set) var acceptedMessages: [LocalChatMessage] = []
    private(set) var outputBudget: Int?
    private var overflowMessage: String?
    private var inputTokenCount = 20
    private var tokensPerMessage: Int?
    private(set) var tokenizedMessages = 0
    private var blockedStream: XCTestExpectation?
    private var cleanupStart: XCTestExpectation?
    private var cleaner: CheckedContinuation<Void, Never>?

    func setOverflowMessage(_ message: String) { overflowMessage = message }
    func setInputTokenCount(_ count: Int) { inputTokenCount = count }
    func setTokensPerMessage(_ count: Int) { tokensPerMessage = count }
    func blockCleanup(started: XCTestExpectation) { cleanupStart = started }
    func blockStream(started: XCTestExpectation) { blockedStream = started }
    func resumeCleanup() { cleaner?.resume(); cleaner = nil }

    func inputTokenCount(for messages: [LocalChatMessage]) async throws -> Int {
        tokenizedMessages += messages.count
        if let tokensPerMessage { return messages.count * tokensPerMessage }
        return messages.contains { $0.content == overflowMessage } ? 4_097 : inputTokenCount
    }

    func makeSession(maximumTokens: Int) async throws -> any LocalModelSession {
        outputBudget = maximumTokens
        return self
    }

    func stream(messages: [LocalChatMessage]) async throws -> AsyncThrowingStream<String, Error> {
        acceptedMessages = messages
        if let blockedStream {
            self.blockedStream = nil
            blockedStream.fulfill()
            try await Task.sleep(for: .seconds(60))
        }
        let text = cleanupStart == nil ? "new" : "old"
        return AsyncThrowingStream {
            $0.yield(text)
            $0.finish()
        }
    }

    func synchronize() async {
        if let cleanupStart {
            self.cleanupStart = nil
            await withCheckedContinuation {
                cleaner = $0
                cleanupStart.fulfill()
            }
        }
    }
}

private extension AsyncThrowingStream where Element == String, Failure == Error {
    func collect() async throws -> String {
        var result = ""
        for try await delta in self { result += delta }
        return result
    }
}
