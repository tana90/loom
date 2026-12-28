import Foundation
import MLXLMCommon

/// The parts of OpenAI's chat completion request that loom acts on.
struct ChatRequest: Decodable, Sendable {
    struct Message: Decodable, Sendable {
        let role: String
        let content: Content?
        /// Another way to send pictures, that of Ollama.
        let images: [Data]?
        let reasoningContent: String?
        let toolCalls: [Call]?
        let toolCallId: String?
        let name: String?

        var parts: [Content.Part] { (images ?? []).map { .picture($0) } + (content?.parts ?? []) }
    }

    struct Call: Decodable, Sendable {
        struct Function: Decodable, Sendable {
            let name: String
            /// A JSON object, encoded as a string.
            let arguments: String?
        }

        let id: String
        let function: Function
    }

    /// What a message says, sent as a string or as a list of parts.
    struct Content: Decodable, Sendable {
        enum Part {
            case text(String)
            case picture(Data)
        }

        private struct SentPart: Decodable {
            struct Address: Decodable {
                let url: String
            }

            let type: String
            let text: String?
            let imageUrl: Address?
        }

        let parts: [Part]

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let text = try? container.decode(String.self) {
                parts = [.text(text)]
                return
            }
            parts = try container.decode([SentPart].self).map { part in
                if let text = part.text { return .text(text) }
                guard let address = part.imageUrl?.url else {
                    throw Failure(
                        status: 400, message: "loom takes text and pictures, not '\(part.type)' content.")
                }
                // loom doesn't load anything from the web by itself.
                guard let match = address.prefixMatch(of: #/data:image\/[^,]*;base64,/#),
                    let picture = Data(base64Encoded: String(address[match.range.upperBound...]))
                else {
                    throw Failure(
                        status: 400, message: "Send pictures in the request, as data:image/png;base64,…")
                }
                return .picture(picture)
            }
        }
    }

    /// Stop sequences, sent as a string or as a list.
    struct Stop: Decodable, Sendable {
        let values: Set<String>

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let value = try? container.decode(String.self) {
                values = [value]
            } else {
                values = try container.decode(Set<String>.self)
            }
        }
    }

    struct StreamOptions: Decodable, Sendable {
        let includeUsage: Bool?
    }

    struct ResponseFormat: Decodable, Sendable {
        let type: String
    }

    let messages: [Message]
    let tools: [[String: JSONValue]]?
    let toolChoice: JSONValue?
    let stream: Bool?
    let streamOptions: StreamOptions?
    let maxTokens: Int?
    let maxCompletionTokens: Int?
    let stop: Stop?
    let temperature: Float?
    let topP: Float?
    let topK: Int?
    let minP: Float?
    let presencePenalty: Float?
    let frequencyPenalty: Float?
    let repetitionPenalty: Float?
    let seed: Int?
    let reasoningEffort: String?
    /// Tokens after which the model has to stop reasoning and go on with the reply.
    let reasoningBudget: Int?
    let chatTemplateKwargs: [String: JSONValue]?
    let responseFormat: ResponseFormat?
    let n: Int?
    /// Whether the conversation may be kept on disk. Only false keeps it off.
    let store: Bool?
    // What the loom that sends it has in its options.
    var contextLimit: Int?
    var isThinking: Bool?

    init(json: Data) throws {
        do {
            self = try JSON.decode(Self.self, from: json)
        } catch let error as DecodingError {
            throw Failure(status: 400, message: "Invalid request: \(error)")
        }
        // Options that would change the meaning of the reply are refused, not ignored.
        if let n, n != 1 {
            throw Failure(status: 400, message: "loom writes one reply per request, not \(n).")
        }
        if let responseFormat, responseFormat.type != "text" {
            throw Failure(status: 400, message: "response_format '\(responseFormat.type)' is not supported.")
        }
        if let toolChoice, toolChoice != .string("auto"), toolChoice != .string("none") {
            throw Failure(status: 400, message: "tool_choice can only be 'auto' or 'none'.")
        }
    }

    var mayCallTools: Bool { toolChoice != .string("none") }

    func parameters(defaults: GenerateParameters) -> GenerateParameters {
        var parameters = defaults
        parameters.temperature = temperature ?? parameters.temperature
        parameters.topP = topP ?? parameters.topP
        parameters.topK = topK ?? parameters.topK
        parameters.minP = minP ?? parameters.minP
        parameters.repetitionPenalty = repetitionPenalty ?? parameters.repetitionPenalty
        // 1 has no effect, but any penalty keeps the MTP layer from guessing.
        if parameters.repetitionPenalty == 1 { parameters.repetitionPenalty = nil }
        parameters.presencePenalty = presencePenalty
        parameters.frequencyPenalty = frequencyPenalty
        parameters.seed = seed.map { UInt64(bitPattern: Int64($0)) }
        return parameters
    }
}

extension ChatRequest.Call {
    func parsed() throws -> ToolCall.Function {
        let json = function.arguments ?? ""
        do {
            let arguments: [String: JSONValue] =
                try json.isEmpty ? [:] : JSONDecoder().decode([String: JSONValue].self, from: Data(json.utf8))
            return ToolCall.Function(name: function.name, arguments: arguments)
        } catch {
            throw Failure(status: 400, message: "The arguments of tool call '\(id)' are not a JSON object.")
        }
    }
}

/// What the engine reports while it answers.
enum ChatEvent: Codable, Sendable {
    /// The request is valid and the model starts reading it.
    case started
    case reasoning(String)
    case text(String)
    case toolCall(ChatResponse.ToolCall)
    /// A tool call that can't be carried out, as the model wrote it.
    case malformedCall(String, problem: String)
    case finished(ChatResponse.FinishReason, Usage, writing: Duration)
}

/// Both a whole reply, which carries a message, and a piece of a streamed one, which carries a delta.
struct ChatResponse: Encodable {
    enum FinishReason: String, Codable {
        case stop, length
        case toolCalls = "tool_calls"
    }

    struct Choice: Encodable {
        let index = 0
        var message: Message?
        var delta: Message?
        var finishReason: FinishReason?
    }

    struct Message: Encodable {
        var role: String?
        var content: String?
        var reasoningContent: String?
        var toolCalls: [ToolCall]?
    }

    struct ToolCall: Codable, Sendable {
        struct Function: Codable, Sendable {
            let name: String
            let arguments: String
        }

        let index: Int
        let id: String
        private(set) var type = "function"
        let function: Function
    }

    let id = "chatcmpl-\(UUID().uuidString)"
    let object: String
    let created = Int(Date.now.timeIntervalSince1970)
    let model: String
    var choices: [Choice] = []
    var usage: Usage?
}

extension ChatResponse.ToolCall {
    init(_ call: MLXLMCommon.ToolCall, index: Int) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        self.index = index
        // OpenAI caps ids at 40 characters.
        id = call.id ?? "call_\(UUID().uuidString.replacing("-", with: "").prefix(24))"
        function = Function(
            name: call.function.name,
            arguments: String(decoding: try encoder.encode(call.function.arguments), as: UTF8.self))
    }
}

struct Usage: Codable, Sendable {
    struct PromptDetails: Codable, Sendable {
        let cachedTokens: Int
    }

    let promptTokens: Int
    let completionTokens: Int
    let totalTokens: Int
    let promptTokensDetails: PromptDetails

    init(prompt: Int, reused: Int, completion: Int) {
        promptTokens = prompt
        completionTokens = completion
        totalTokens = prompt + completion
        promptTokensDetails = PromptDetails(cachedTokens: reused)
    }
}

struct ModelList: Encodable {
    struct Model: Encodable {
        let id: String
        let object = "model"
        let created = 0
        let ownedBy = "loom"
    }

    let object = "list"
    let data: [Model]
}

struct ErrorResponse: Encodable {
    struct Details: Encodable {
        let message: String
        let type: String
        let code: String?
    }

    let error: Details

    init(_ failure: Failure) {
        error = Details(
            message: failure.message,
            type: failure.status < 500 ? "invalid_request_error" : "server_error",
            code: failure.code)
    }
}

/// OpenAI spells its keys in snake case.
enum JSON {
    static func decode<Value: Decodable>(_ type: Value.Type, from data: Data) throws -> Value {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(type, from: data)
    }

    static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = .withoutEscapingSlashes
        return try encoder.encode(value)
    }
}
