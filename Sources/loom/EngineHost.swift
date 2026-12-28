import Foundation
import Network
import Synchronization

/// The process that has the model in memory. All looms of the user share it: the first one starts it, and it
/// ends some seconds after the last one has left.
final class EngineHost: Sendable {
    /// The same for looms that keep their things in different folders, which may be on a disk in ExFAT, where
    /// there can't be a socket.
    private static let place = URL.cachesDirectory.appending(path: "loom")
    /// Where the looms find it.
    static let socket = place.appending(path: "engine.sock")
    /// What it writes there helps when it ends unexpectedly.
    private static let notes = place.appending(path: "engine.log")

    private struct State {
        var model: URL
        /// Where the looms hear of another model.
        var looms: [UUID: AsyncStream<URL>.Continuation] = [:]
        /// What still has to be written to disk, also for looms that have left.
        var saves = 0
        /// Until then it waits for somebody to come.
        var deadline = ContinuousClock.now + .seconds(10)

        var isNeeded: Bool { !looms.isEmpty || saves > 0 || ContinuousClock.now < deadline }
    }

    private static let mismatch = CommandError(
        "a loom of another version has the model in memory; close it first")

    private let options: Options
    private let engine: Engine
    private let state: Mutex<State>

    private init(options: Options) {
        self.options = options
        engine = Engine(options: options)
        state = Mutex(State(model: options.model))
    }

    /// Starts the process. It goes on when the terminal is closed or this loom ends.
    static func start(with options: Options) throws -> pid_t {
        let program = Bundle.main.executablePath ?? CommandLine.arguments[0]
        let arguments = [
            program, "engine", options.model.path, "--context", "\(options.contextLimit)",
            "--cache", "\(options.cacheGigabytes)",
        ] + (options.isForced ? ["--force"] : [])
        try FileManager.default.createDirectory(
            at: notes.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: notes)
        let output = try FileHandle(forWritingTo: notes)
        return try Shell.spawn(arguments, output: output.fileDescriptor)
    }

    /// The last thing that the process wrote, if anything.
    static var lastWords: String {
        let text = (try? String(contentsOf: notes, encoding: .utf8)) ?? ""
        return text.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
    }

    /// What the process does, until nobody needs it any more.
    static func run(with options: Options) async throws {
        // Otherwise the disk with the folder that it was started in couldn't be taken off.
        FileManager.default.changeCurrentDirectoryPath(place.path)
        guard try await isAlone() else { return }
        let host = EngineHost(options: options)
        while host.state.withLock({ $0.isNeeded }) {
            // The user may delete the cache at any time.
            if !socket.exists { try host.listen() }
            try await Task.sleep(for: .milliseconds(500))
        }
        // The user may just have deleted it.
        try? FileManager.default.removeItem(at: socket)
    }

    /// Makes sure that no two of them run, as each would load a model. Waits for one that is about to end.
    private static func isAlone() async throws -> Bool {
        // The lock belongs to the process and goes with it, however it ends.
        let folder = open(place.path, O_RDONLY | O_CLOEXEC)
        let start = ContinuousClock.now
        while flock(folder, LOCK_EX | LOCK_NB) != 0 {
            if isListening { return false }
            if ContinuousClock.now - start > .seconds(10) {
                throw CommandError("can't lock \(place.path): \(String(cString: strerror(errno)))")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        // Left over from one that didn't end by itself.
        if socket.exists { try FileManager.default.removeItem(at: socket) }
        return true
    }

    /// Whether somebody answers there. The file alone may be left over, and `Connection` would wait for ever.
    static var isListening: Bool {
        let end = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(end) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let size = MemoryLayout.size(ofValue: address.sun_path)
        _ = withUnsafeMutableBytes(of: &address.sun_path) { path in
            socket.path.withCString { strlcpy(path.baseAddress!, $0, size) }
        }
        return withUnsafePointer(to: address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(end, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
    }

    private func listen() throws {
        let folder = Self.socket.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let listener = try NetworkListener<TCP>(
            using: .parameters { TCP() }.localEndpoint(.unix(path: Self.socket.path)))
        Task {
            do {
                try await listener.run { [self] in await serve($0) }
            } catch where !Self.isListening {
                log("can't listen at \(Self.socket.path): \(error)")
                quick_exit(1)
            } catch {
                // On a very busy Mac the one before it may only just have begun.
            }
        }
    }

    // MARK: - Orders

    /// Carries out one order. The connection closes when this returns.
    private func serve(_ connection: Connection) async {
        var lines = Lines(of: connection)
        do {
            let order = try await lines.next(Order.self)
            let request = try await lines.bytes(order.length)
            await withTaskGroup(of: Void.self) { group in
                group.addTask { [self] in await answer(order, request, on: connection) }
                group.addTask { await connection.waitUntilClosed() }
                // When the loom stops waiting or ends, so must the GPU.
                await group.next()
                group.cancelAll()
            }
        } catch is DecodingError {
            try? await connection.sendLine(Answer.failure(Problem(Self.mismatch)))
        } catch {
            // The loom only looked whether somebody is here, or is gone.
        }
    }

    private func answer(_ order: Order, _ request: Data, on connection: Connection) async {
        let (answers, continuation) = AsyncStream.makeStream(of: Answer.self)
        async let work: Void = {
            do {
                try await carryOut(order, request) { continuation.yield($0) }
                continuation.yield(.done)
            } catch {
                continuation.yield(.failure(Problem(error)))
            }
            continuation.finish()
        }()
        do {
            for await answer in answers { try await connection.sendLine(answer) }
        } catch {
            // Nobody is left to answer.
        }
        await work
    }

    private func carryOut(
        _ order: Order, _ request: Data, answer: @escaping @Sendable (Answer) -> Void
    ) async throws {
        guard order.version == Order.version else { throw Self.mismatch }
        if order.isForced { engine.isForced.store(true, ordering: .relaxed) }
        let report: @Sendable (Status.Activity) -> Void = { answer(.activity($0)) }
        let tell: (URL) -> Void = { [engine] in
            answer(.model($0, process: getpid(), isLoaded: engine.isLoaded.load(ordering: .relaxed)))
        }
        if order.kind == .join { return try await keep(order, tell: tell) }
        engine.orders.add(1, ordering: .relaxed)
        defer { engine.orders.subtract(1, ordering: .relaxed) }
        switch order.kind {
        case .look, .join:
            // Otherwise it only waits for its end.
            if let model = state.withLock({ $0.looms.isEmpty ? nil : $0.model }) { tell(model) }
        case .reply:
            try await engine.generate(chat(request, for: order), report: report) { answer(.event($0)) }
        case .readAhead: try await engine.readAhead(chat(request, for: order), report: report)
        case .leadOfYes:
            answer(.lead(try await engine.leadOfYes(in: chat(request, for: order), report: report)))
        case .save: try await save(request.isEmpty ? nil : chat(request, for: order))
        case .change: if let model = order.model { try await change(to: model) }
        }
    }

    private func change(to model: URL) async throws {
        try await engine.change(to: model)
        state.withLock {
            $0.model = model
            $0.looms.values.forEach { $0.yield(model) }
        }
    }

    private func chat(_ json: Data, for order: Order) throws -> ChatRequest {
        var request = try ChatRequest(json: json)
        (request.contextLimit, request.isThinking) = (order.contextLimit, order.isThinking)
        return request
    }

    /// Counts a loom as long as it is there, and tells it which model is at work.
    private func keep(_ order: Order, tell: (URL) -> Void) async throws {
        let (models, continuation) = AsyncStream.makeStream(of: URL.self)
        let id = UUID()
        let isFirst = state.withLock {
            defer { $0.looms[id] = continuation }
            return $0.looms.isEmpty
        }
        defer {
            state.withLock {
                $0.looms[id] = nil
                // A large model takes a quarter of a minute to load, and often loom is started again at once.
                $0.deadline = .now + .seconds(3)
            }
        }
        // Left over from a loom that has just ended.
        if isFirst, let model = order.model, model.path != state.withLock({ $0.model.path }) {
            try await change(to: model)
        }
        // Whoever starts loom should hear it, not only the one who sends the first request.
        if !engine.isLoaded.load(ordering: .relaxed), !order.isForced {
            try await Room.wait(for: state.withLock { $0.model }, with: options)
        }
        tell(state.withLock { $0.model })
        for await model in models { tell(model) }
    }

    /// Goes on when the loom has left meanwhile.
    private func save(_ request: ChatRequest?) async throws {
        state.withLock { $0.saves += 1 }
        try await Task {
            defer { state.withLock { $0.saves -= 1 } }
            try await engine.save(request)
        }.value
    }
}
