import Foundation
import MLXLMCommon
import Tokenizers

struct ChatTokenizerLoader: TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        let upstream = try await AutoTokenizer.from(modelFolder: directory)
        let file = directory.appending(path: "chat_template.jinja")
        guard file.exists else {
            return ChatTokenizer(upstream: upstream, template: nil)
        }
        // The template of Qwen3.5 removes the think block from older replies whenever the user writes again,
        // and the model has to read the whole last exchange once more. An empty block, as there is without
        // reasoning, can stay instead. Old thoughts can't: after a few of them, replies repeat themselves.
        let isRecent = "loop.index0 > ns.last_query_index"
        let template = try String(contentsOf: file, encoding: .utf8)
            .replacing(isRecent, with: "\(isRecent) or not (enable_thinking or reasoning_content)")
        return ChatTokenizer(upstream: upstream, template: template)
    }
}

/// Lets MLX use a Hugging Face tokenizer.
struct ChatTokenizer: MLXLMCommon.Tokenizer {
    let upstream: any Tokenizers.Tokenizer
    /// Replaces the template from the tokenizer's own configuration.
    let template: String?

    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }

    func convertTokenToId(_ token: String) -> Int? { upstream.convertTokenToId(token) }

    func convertIdToToken(_ id: Int) -> String? { upstream.convertIdToToken(id) }

    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        try upstream.applyChatTemplate(
            messages: messages,
            chatTemplate: template.map { .literal($0) },
            addGenerationPrompt: true,
            truncation: false,
            maxLength: nil,
            tools: tools,
            additionalContext: additionalContext
        )
    }
}
