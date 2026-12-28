import Foundation
import Network
import Synchronization

/// The engine as one loom sees it. It runs in a process of its own, `EngineHost`, that all looms of the user
/// share, so that the model is in memory only once.
actor SharedEngine {
    /// Can be read at any time. It is only about this loom's own requests.
    nonisolated let status = Mutex(Status())
    /// The model at work. Any loom can change it for all of them.
    nonisolated let model: Mutex<URL>
    /// The process that has it.
    nonisolated let host = Mutex<pid_t>(0)

    private nonisolated let options: Options
    private var joining: Task<Void, any Error>?
    /// Hears from the engine for as long as both run.
    private var membership: Task<Void, Never>?
    /// Told when another model takes the place of the one at work.
    private var onChange: (@Sendable (URL) -> Void)?

    /// Throws if there is no room for the model, so that whoever starts loom hears it at once.
    init(for options: Options) async throws {
        self.options = options
        model = Mutex(options.model)
        try await join()
    }

    /// The model that other looms have at work, if there are any.
    static func modelAtWork() async -> URL? {
        guard EngineHost.isListening else { return nil }
        let connection = Self.connection()
        var lines = Lines(of: connection)
        // If this fails, so will joining, and then it is told.
        try? await connection.sendLine(Order(.look))
        guard case .model(let model, _, _)? = try? await lines.next(Answer.self) else { return nil }
        return model
    }

    func setOnChange(_ action: @escaping @Sendable (URL) -> Void) { onChange = action }

    // MARK: - Requests, chat completions in JSON

    nonisolated func generate(_ request: Data, emit: @Sendable (ChatEvent) -> Void) async throws {
        status.withLock {
            $0.open += 1
            $0.total += 1
        }
        defer { status.withLock { $0.open -= 1 } }
        try await carryOut(Order(.reply, from: options), request) {
            if case .event(let event) = $0 { emit(event) }
        }
    }

    /// Reads the conversation in `request` up to the last message, which is yet to be written. The reply to
    /// it will start sooner.
    nonisolated func readAhead(_ request: Data) async throws {
        try await carryOut(Order(.readAhead, from: options), request)
    }

    /// How far yes is ahead of no as the answer to `request`.
    nonisolated func leadOfYes(in request: Data) async throws -> Float {
        var lead: Float = 0
        try await carryOut(Order(.leadOfYes, from: options), request) {
            if case .lead(let value) = $0 { lead = value }
        }
        return lead
    }

    /// Writes to disk what the model has read, so that it can go on from there another day: of the
    /// conversation in `request`, or of all.
    func save(_ request: Data = Data()) async throws {
        // Without the engine there is nothing left to save.
        guard membership != nil else { return }
        try await carryOut(Order(.save, from: options), request)
    }

    /// Goes on with another model, also in the other looms.
    nonisolated func change(to new: URL) async throws {
        var order = Order(.change, from: options)
        order.model = new
        try await carryOut(order)
    }

    private nonisolated func carryOut(
        _ order: Order, _ request: Data = Data(), handle: (Answer) -> Void = { _ in }
    ) async throws {
        var order = order
        order.length = request.count
        defer {
            status.withLock {
                // Unless the engine has ended.
                if case .asleep = $0.activity { return }
                $0.activity = .idle
            }
        }
        do {
            let connection = try await connected()
            var lines = Lines(of: connection)
            try await connection.sendLine(order, and: request)
            while true {
                switch try await lines.next(Answer.self) {
                case .activity(let activity): status.withLock { $0.activity = activity }
                case .failure(let problem): throw problem.error
                case .done: return
                case let answer: handle(answer)
                }
            }
        } catch let error where error is ClientGone || error is NWError {
            try Task.checkCancellation()
            throw Setback(errorDescription: "The engine ended unexpectedly. \(EngineHost.lastWords)")
        }
    }

    // MARK: - The process

    private static func connection() -> Connection {
        Connection(to: .unix(path: EngineHost.socket.path)) { TCP() }
    }

    private func connected() async throws -> Connection {
        for _ in 0..<100 {
            if membership == nil { try await join() }
            if EngineHost.isListening { return Self.connection() }
            // The user has deleted the cache, and it takes a moment until the engine can be found again. Or
            // it has just ended.
            try await Task.sleep(for: .milliseconds(20))
        }
        throw ClientGone()
    }

    /// Counts this loom as one that needs the engine. Several requests may want that at once.
    private func join() async throws {
        if joining == nil {
            joining = Task {
                defer { joining = nil }
                try await enter()
            }
        }
        try await joining?.value
    }

    private func enter() async throws {
        // The one at work may be another than this loom was started with.
        var options = options
        options.model = model.withLock { $0 }
        let start = ContinuousClock.now
        var process: pid_t?
        while ContinuousClock.now - start < .seconds(15) {
            do {
                if EngineHost.isListening { return try await introduce() }
            } catch let error where error is ClientGone || error is NWError {
                // It was just about to end.
            }
            var ending: Int32 = 0
            if process == nil {
                process = try EngineHost.start(with: options)
            } else if let ended = process, waitpid(ended, &ending, WNOHANG) == ended {
                // Without an error, another one was faster.
                guard ending == 0 else { break }
                process = nil
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Setback(errorDescription: "The engine doesn't start. \(EngineHost.lastWords)")
    }

    private func introduce() async throws {
        let connection = Self.connection()
        var lines = Lines(of: connection)
        var order = Order(.join, from: options)
        order.model = model.withLock { $0 }
        try await connection.sendLine(order)
        switch try await lines.next(Answer.self) {
        case .model(let model, let process, let isLoaded):
            self.model.withLock { $0 = model }
            host.withLock { $0 = process }
            status.withLock { $0.activity = isLoaded ? .idle : .asleep }
            // After the engine has ended, another loom may have started it with another model.
            onChange?(model)
        case .failure(let problem): throw problem.error
        default: throw ClientGone()
        }
        membership = Task { [lines] in await hear(lines) }
    }

    private func hear(_ lines: Lines) async {
        var lines = lines
        while case .model(let new, _, _)? = try? await lines.next(Answer.self) {
            model.withLock { $0 = new }
            onChange?(new)
        }
        // It has ended. The next request starts another one.
        membership = nil
        status.withLock { $0.activity = .asleep }
    }
}
