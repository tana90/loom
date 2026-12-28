import Foundation
import Network
import Synchronization

struct Server: Sendable {
    let options: Options
    let engine: SharedEngine

    private var modelID: String { engine.model.withLock { $0.lastPathComponent } }

    func run() async throws {
        if modelID != options.modelID {
            log("\(modelID) is already in memory, so other programs get that one")
        }
        // While the network is served this Mac stays awake: a request from outside wouldn't wake it.
        let awake = ProcessInfo.processInfo.beginActivity(
            options: options.isPrivate ? [] : .idleSystemSleepDisabled, reason: "loom serve")
        defer { ProcessInfo.processInfo.endActivity(awake) }
        let listener = try NetworkListener<TCP>(
            using: .parameters { TCP().noDelay(true) }
                .localEndpoint(.hostPort(host: NWEndpoint.Host(options.host), port: options.port))
                // Lets a restart take the port back at once.
                .localEndpointReuseAllowed(true))
        listener.onStateUpdate { _, state in
            switch state {
            case .ready:
                let dashboard = Dashboard(options: options, engine: engine)
                if isatty(STDERR_FILENO) == 1 {
                    Task { await dashboard.run() }
                } else {
                    log("serving \(modelID) at \(dashboard.url)")
                }
            case .waiting(let error), .failed(let error):
                log("cannot listen on \(options.host):\(options.port.rawValue): \(error)")
                exit(1)
            default: break
            }
        }
        let work = Task {
            try await listener.run { connection in
                await serve(connection)
            }
        }
        // Ctrl-C, a shutdown and a closed terminal end the work, and then loom, once it has saved what the
        // model has read. Without a terminal, as after nohup, it stays.
        let numbers = [SIGINT, SIGTERM] + (isatty(STDERR_FILENO) == 1 ? [SIGHUP] : [])
        let signals = numbers.map { number in
            signal(number) { if $0 == SIGHUP { forgetTerminal() } }
            let source = DispatchSource.makeSignalSource(signal: number)
            source.setEventHandler { @Sendable in
                // Whoever doesn't want to wait can press Ctrl-C again. SIGHUP comes twice by itself.
                if number == SIGINT, work.isCancelled { quick_exit(130) }
                work.cancel()
            }
            source.activate()
            return source
        }
        defer { for source in signals { source.cancel() } }
        try await work.value
        try await engine.save()
        hidePanel()
        throw CancellationError()
    }

    /// Handles one request. The connection closes when this returns.
    private func serve(_ connection: Connection) async {
        do {
            let request = try await connection.readRequest()
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await answer(request, on: connection) }
                group.addTask { await connection.waitUntilClosed() }
                // Whichever ends first ends the other: when the client hangs up, the GPU must stop.
                // Cancelling a read closes the connection, so by then the answer has to be out.
                await group.next()
                group.cancelAll()
            }
        } catch {
            await report(error, to: connection)
        }
    }

    private func answer(_ request: HTTPRequest, on connection: Connection) async {
        do {
            switch (request.method, request.path) {
            case ("GET", "/v1/models"):
                try await connection.respond(with: ModelList(data: [.init(id: modelID)]))
            case ("POST", "/v1/chat/completions"):
                try await chat(request.body, on: connection)
            default:
                throw Failure(status: 404, message: "Nothing at \(request.method) \(request.path).")
            }
        } catch {
            await report(error, to: connection)
        }
    }

    private func chat(_ json: Data, on connection: Connection) async throws {
        let request = try ChatRequest(json: json)
        let (events, continuation) = AsyncThrowingStream.makeStream(of: ChatEvent.self)
        async let generation: Void = {
            do {
                try await generate(json) { continuation.yield($0) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }()
        if request.stream == true {
            try await stream(
                events, withUsage: request.streamOptions?.includeUsage == true, to: connection)
        } else {
            try await send(events, to: connection)
        }
        await generation
    }

    private func generate(_ request: Data, emit: @Sendable (ChatEvent) -> Void) async throws {
        let start = ContinuousClock.now
        let first = Mutex<ContinuousClock.Instant?>(nil)
        try await engine.generate(request) { event in
            emit(event)
            switch event {
            case .started: break
            case .finished(_, let usage, let writing):
                let waited = ((first.withLock { $0 } ?? .now) - start).seconds
                let speed = Double(usage.completionTokens) / writing.seconds
                let timing = String(format: "first token after %.2f s, %.1f tokens/s", waited, speed)
                let cached = usage.promptTokensDetails.cachedTokens
                log(
                    "read \(usage.promptTokens) tokens (\(cached) cached), "
                        + "wrote \(usage.completionTokens), \(timing)")
            default: first.withLock { $0 = $0 ?? .now }
            }
        }
    }

    private func stream(
        _ events: AsyncThrowingStream<ChatEvent, any Error>, withUsage: Bool, to connection: Connection
    ) async throws {
        var response = ChatResponse(object: "chat.completion.chunk", model: modelID)
        var usage: Usage?
        var isOpen = false
        do {
            for try await event in events {
                var delta = ChatResponse.Message()
                var finish: ChatResponse.FinishReason?
                switch event {
                case .started:
                    try await connection.openEventStream()
                    isOpen = true
                    delta.role = "assistant"
                case .reasoning(let text): delta.reasoningContent = text
                // A malformed call is shown as the model wrote it, not dropped.
                case .text(let text), .malformedCall(let text, _): delta.content = text
                case .toolCall(let call): delta.toolCalls = [call]
                case .finished(let reason, let total, _):
                    finish = reason
                    usage = total
                }
                response.choices = [.init(delta: delta, finishReason: finish)]
                try await connection.sendEvent(response)
            }
        } catch let error where isOpen && !isDisconnection(error) {
            // The status line is already out, so the error travels as an event.
            try await connection.sendEvent(ErrorResponse(failure(from: error)))
            return try await connection.closeEventStream()
        }
        // Cancellation ends the events too, without an error.
        try Task.checkCancellation()
        if withUsage {
            response.choices = []
            response.usage = usage
            try await connection.sendEvent(response)
        }
        try await connection.closeEventStream()
    }

    private func send(
        _ events: AsyncThrowingStream<ChatEvent, any Error>, to connection: Connection
    ) async throws {
        var response = ChatResponse(object: "chat.completion", model: modelID)
        var message = ChatResponse.Message(role: "assistant")
        var finish: ChatResponse.FinishReason?
        for try await event in events {
            switch event {
            case .started: break
            case .reasoning(let text): message.reasoningContent = (message.reasoningContent ?? "") + text
            case .text(let text), .malformedCall(let text, _):
                message.content = (message.content ?? "") + text
            case .toolCall(let call): message.toolCalls = (message.toolCalls ?? []) + [call]
            case .finished(let reason, let usage, _):
                finish = reason
                response.usage = usage
            }
        }
        try Task.checkCancellation()
        response.choices = [.init(message: message, finishReason: finish)]
        try await connection.respond(with: response)
    }

    private func report(_ error: any Error, to connection: Connection) async {
        // Nobody is left to answer.
        if isDisconnection(error) { return }
        let failure = self.failure(from: error)
        do {
            try await connection.respond(status: failure.status, with: ErrorResponse(failure))
        } catch {
            log("could not report an error to the client: \(error)")
        }
    }

    private func isDisconnection(_ error: any Error) -> Bool {
        error is ClientGone || error is CancellationError || error is NWError
    }

    private func failure(from error: any Error) -> Failure {
        if let failure = error as? Failure { return failure }
        log(describe(error))
        return Failure(status: 500, message: describe(error))
    }
}
