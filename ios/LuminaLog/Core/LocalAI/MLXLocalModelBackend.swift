import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import Tokenizers

struct MLXLocalModelBackend: LocalModelBackend {
    func load(from directory: URL) async throws -> any LocalModelContainer {
        guard LocalModelDevice.current.supportsInference else { throw LocalModelError.deviceUnavailable }
        Memory.cacheLimit = 20 * 1_024 * 1_024
        let container = try await LLMModelFactory.shared.loadContainer(
            from: directory,
            using: LocalTokenizerLoader()
        )
        return MLXLocalContainer(container: container)
    }

    func releaseCache() async {
        Memory.clearCache()
    }
}

private let reasoningDisabled: [String: any Sendable] = ["enable_thinking": false]

private struct MLXLocalContainer: LocalModelContainer {
    let container: ModelContainer

    func inputTokenCount(for messages: [LocalChatMessage]) async throws -> Int {
        let prepared = try await container.prepare(
            input: UserInput(chat: messages.map(\.mlxMessage), additionalContext: reasoningDisabled)
        )
        return prepared.text.tokens.size
    }

    func makeSession(maximumTokens: Int) async throws -> any LocalModelSession {
        MLXLocalSession(container: container, maximumTokens: maximumTokens)
    }
}

private actor MLXLocalSession: LocalModelSession {
    private let session: ChatSession

    init(container: ModelContainer, maximumTokens: Int) {
        session = ChatSession(
            container,
            generateParameters: .init(maxTokens: maximumTokens),
            additionalContext: reasoningDisabled
        )
    }

    func stream(messages: [LocalChatMessage]) async throws -> AsyncThrowingStream<String, Error> {
        session.streamResponse(to: messages.map(\.mlxMessage))
    }

    func synchronize() async {
        await session.synchronize()
        await session.clear()
    }
}

private extension LocalChatMessage {
    var mlxMessage: MLXLMCommon.Chat.Message {
        switch role {
        case .system: .system(content)
        case .user: .user(content)
        case .assistant: .assistant(content)
        }
    }
}

private struct LocalTokenizerLoader: MLXLMCommon.TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        try await LocalTokenizer(upstream: Tokenizers.AutoTokenizer.from(modelFolder: directory))
    }
}

private struct LocalTokenizer: MLXLMCommon.Tokenizer {
    let upstream: any Tokenizers.Tokenizer

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }

    func convertTokenToId(_ token: String) -> Int? { upstream.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { upstream.convertIdToToken(id) }
    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }

    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        do {
            return try upstream.applyChatTemplate(
                messages: messages,
                tools: tools,
                additionalContext: additionalContext
            )
        } catch Tokenizers.TokenizerError.missingChatTemplate {
            throw MLXLMCommon.TokenizerError.missingChatTemplate
        }
    }
}
