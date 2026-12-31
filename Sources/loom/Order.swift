import Foundation
import MLX
import Network

/// What a loom wants from the engine's process, in a line of JSON. A request to the model follows it as
/// OpenAI has it, because that is how the programs send it that use `loom serve`.
struct Order: Codable, Sendable {
    enum Kind: String, Codable {
        /// From then on the loom counts as one that needs the engine, until the connection closes. If no
        /// other one is there, it gets the model that it names.
        case join
        /// Only wants to know which model is at work.
        case look
        case reply, readAhead, leadOfYes
        /// Writes to disk what the model has read of the conversation in the request or, without one, of all.
        case save
        case change
    }

    /// To be raised when orders or answers change, as an older loom may still be running. The engine of the
    /// first version doesn't encrypt what it writes to disk.
    static let version = 2

    var version = Self.version
    let kind: Kind
    // What the options of the loom say.
    let contextLimit: Int?
    let isThinking: Bool?
    let isForced: Bool
    /// For `join` and `change`.
    var model: URL?
    /// Bytes of the request.
    var length = 0

    init(_ kind: Kind, from options: Options? = nil) {
        self.kind = kind
        contextLimit = options?.contextLimit
        isThinking = options?.thinking
        isForced = options?.isForced == true
    }
}

/// What comes back for an order, each in a line of JSON. The last one is `done` or `failure`.
enum Answer: Codable, Sendable {
    /// The model at work, the process that has it, and whether it is in memory already. Who has joined gets
    /// this again when another model takes its place.
    case model(URL, process: pid_t, isLoaded: Bool)
    case activity(Status.Activity)
    case event(ChatEvent)
    case lead(Float)
    case failure(Problem)
    case done
}

/// An error on its way to a loom.
struct Problem: Codable, Sendable {
    let message: String
    /// Of a request that the model can't take.
    let status: Int?
    let code: String?
    /// Whether the GPU failed.
    let isSetback: Bool

    init(_ error: any Error) {
        message = describe(error)
        status = (error as? Failure)?.status
        code = (error as? Failure)?.code
        isSetback = error is MLXError && message.localizedCaseInsensitiveContains("metal")
    }

    var error: any Error {
        if let status { return Failure(status: status, message: message, code: code) }
        return isSetback ? Setback(errorDescription: "The GPU failed. \(message)") : CommandError(message)
    }
}

/// The GPU failed, or the engine's process ended. Mostly other programs only need the memory for a while, so
/// the same may work later.
struct Setback: LocalizedError {
    let errorDescription: String?
}

/// Takes apart what comes over a connection.
struct Lines {
    let connection: Connection
    private var received = Data()

    init(of connection: Connection) { self.connection = connection }

    /// The next line. Throws `ClientGone` when the other side has closed the connection.
    mutating func next<Value: Decodable>(_ type: Value.Type) async throws -> Value {
        while true {
            if let end = received.firstIndex(of: UInt8(ascii: "\n")) {
                let line = received[..<end]
                received = Data(received[(end + 1)...])
                return try JSONDecoder().decode(type, from: line)
            }
            received += try await connection.readBytes(atMost: 64 << 10)
        }
    }

    /// What follows the lines.
    mutating func bytes(_ count: Int) async throws -> Data {
        while received.count < count {
            received += try await connection.readBytes(atMost: count - received.count)
        }
        return received.prefix(count)
    }
}

extension NetworkConnection where ApplicationProtocol == TCP {
    func sendLine(_ value: some Encodable, and rest: Data = Data()) async throws {
        try await send(JSONEncoder().encode(value) + Data("\n".utf8) + rest)
    }
}
