import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXVLM
import Synchronization

/// What the engine is doing, for the terminal.
struct Status {
    enum Activity: Codable {
        /// The model isn't in memory.
        case asleep
        case loading
        case idle
        case reading(Int, of: Int)
        case writing(Int, since: ContinuousClock.Instant)

        var description: String {
            switch self {
            case .asleep: return "asleep, the next request loads the model"
            case .loading: return "loading the model"
            case .idle: return "waiting for requests"
            case .reading(let read, let total): return "reading, \(read) of \(total) tokens"
            case .writing(let written, let first):
                // Without MTP the clock starts once the first token is out, so that one doesn't count.
                let speed = Double(written - 1) / (ContinuousClock.now - first).seconds
                return "writing, \(written) tokens, \(String(format: "%.1f", speed)) tokens/s"
            }
        }
    }

    var activity = Activity.asleep
    /// Requests that don't have their whole reply yet.
    var open = 0
    var total = 0
}

/// Owns the model, in the process of `EngineHost`. Requests that come at the same time take turns at it, so
/// that a question in one loom doesn't have to wait for a long reply in another.
actor Engine {
    /// A request at work.
    private final class Turn {
        /// How long it has had the GPU.
        var used: Duration
        /// Set while another one has it.
        var wait: CheckedContinuation<Void, Never>?

        init(used: Duration) { self.used = used }
    }

    // MLX blocks its thread while the GPU works, which Swift's shared thread pool must not do.
    private nonisolated let queue = DispatchSerialQueue(label: "loom.engine", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    /// Whether the model is in memory or on its way there. Can be read at any time.
    nonisolated let isLoaded = Atomic(false)
    /// Orders that aren't carried out yet, also those that can't get in here because a request is at work.
    nonisolated let orders = Atomic(0)
    /// Whether the model loads even when there isn't enough memory for it.
    nonisolated let isForced: Atomic<Bool>

    private var options: Options
    private var model: LoadedModel?
    /// What keeps the model in the GPU's memory.
    private var hold: WiredMemoryTicket?
    /// What went wrong with the conversations on disk. Without them the model only has more to read.
    private var cacheProblem: (any Error)?
    private var loading: Task<Void, any Error>?
    private var turns: [Turn] = []
    /// When the turn began of the one that has the GPU.
    private var turnStart = ContinuousClock.now
    /// Whether requests have to wait until another model is in the place of this one.
    private var isChanging = false

    init(options: Options) {
        self.options = options
        isForced = Atomic(options.isForced)
    }

    /// Drops the model and goes on with another one, which the next request loads. If there is no room for
    /// that one, all stays as it is.
    func change(to new: URL) async throws {
        while isChanging { try await Task.sleep(for: .milliseconds(50)) }
        // A load can't be stopped.
        _ = await loading?.result
        let released = model.map { Memory.activeMemory - $0.tables + Memory.cacheMemory } ?? 0
        if !isForced.load(ordering: .relaxed) {
            try Room.check(for: new, with: options, releasing: released)
        }
        isChanging = true
        defer { isChanging = false }
        // The requests of other looms come to their end with the model that they began with.
        while !turns.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        options.model = new
        // Before a model was loaded, MLX can't be asked for anything.
        guard model != nil else { return }
        // If this fails, the model only has more to read when it comes back.
        try? model?.save()
        let hold = hold
        (model, self.hold) = (nil, nil)
        isLoaded.store(false, ordering: .relaxed)
        _ = await hold?.end()
        Memory.clearCache()
        try? await Room.wait(for: new, with: options)
    }

    func generate(
        _ request: ChatRequest, report: @escaping (Status.Activity) -> Void,
        emit: @escaping (ChatEvent) -> Void
    ) async throws {
        try await withModel(report) { model, pause in
            try await model.generate(request, report: report, emit: emit, pause: pause)
        }
    }

    /// Reads the conversation in `request` up to the last message, which is yet to be written. The reply to
    /// it will start sooner.
    func readAhead(_ request: ChatRequest, report: @escaping (Status.Activity) -> Void) async throws {
        try await withModel(report) { model, pause in
            try await model.readAhead(request, report: report, pause: pause)
        }
    }

    /// How far yes is ahead of no as the answer to `request`.
    func leadOfYes(
        in request: ChatRequest, report: @escaping (Status.Activity) -> Void
    ) async throws -> Float {
        try await withModel(report) { model, pause in
            try await model.leadOfYes(in: request, pause: pause)
        }
    }

    /// Does `work` in turns with other requests.
    private func withModel<Value>(
        _ report: (Status.Activity) -> Void,
        _ work: nonisolated(nonsending) (LoadedModel, LoadedModel.Pause) async throws -> Value
    ) async throws -> Value {
        if model == nil || isChanging { report(.loading) }
        while isChanging { try await Task.sleep(for: .milliseconds(50)) }
        let turn = await begin()
        defer { end(turn) }
        try Task.checkCancellation()
        let model = try await loadedModel()
        try Task.checkCancellation()
        return try await model.attempt { try await work($0) { await pause(turn) } }
    }

    // MARK: - Turns

    private func begin() async -> Turn {
        // It isn't given back the time before it came.
        let turn = Turn(used: turns.map(\.used).min() ?? .zero)
        turns.append(turn)
        model?.isShared = turns.count > 1
        if turns.count > 1 { await withCheckedContinuation { turn.wait = $0 } }
        turnStart = .now
        return turn
    }

    /// Lets the request go on that has had the GPU for the shortest time.
    private func pause(_ turn: Turn) async {
        // Otherwise a new one couldn't even get in here. For a request alone it would only take time.
        if orders.load(ordering: .relaxed) > 1 { await Task.yield() }
        turn.used += .now - turnStart
        if let next = turns.min(by: { $0.used < $1.used }), next !== turn {
            await withCheckedContinuation {
                turn.wait = $0
                wake(next)
            }
        }
        turnStart = .now
    }

    private func end(_ turn: Turn) {
        turns.removeAll { $0 === turn }
        model?.isShared = turns.count > 1
        if let next = turns.min(by: { $0.used < $1.used }) { wake(next) }
    }

    private func wake(_ turn: Turn) {
        turn.wait?.resume()
        turn.wait = nil
    }

    // MARK: - The model

    private func loadedModel() async throws -> LoadedModel {
        while true {
            if let model { return model }
            // Requests that arrive while the model loads wait for the same load.
            if loading == nil {
                loading = Task {
                    defer { loading = nil }
                    try await loadModel()
                }
            }
            if let loading { try await wait(for: loading) }
        }
    }

    /// Ends when the caller is cancelled, which waiting for the task's value wouldn't. The load goes on.
    private func wait(for loading: Task<Void, any Error>) async throws {
        let end = AsyncThrowingStream<Never, any Error> { end in
            Task {
                do {
                    try await loading.value
                    end.finish()
                } catch {
                    end.finish(throwing: error)
                }
            }
        }
        for try await _ in end {}
        try Task.checkCancellation()
    }

    private func loadModel() async throws {
        // Other programs may have taken the memory since loom started.
        if !isForced.load(ordering: .relaxed) { try Room.check(for: options.model, with: options) }
        isLoaded.store(true, ordering: .relaxed)
        defer { isLoaded.store(model != nil, ordering: .relaxed) }
        // MLX reads this when it first touches the GPU. macOS drops the hold below after a second or two
        // without work, unless it is renewed.
        setenv("MLX_METAL_RESIDENCY_REFRESH_INTERVAL_MS", "500", 1)
        try Kernels.install()
        // The model stays in memory until loom ends. Otherwise macOS compresses it at every pause when other
        // programs need room, and the next step has to wait for it. Held only once it is loaded, it would be
        // compressed on the way there, and memory of other programs moved to disk.
        let size = try min(Room.size(of: options.model), GPU.maxRecommendedWorkingSetBytes() ?? 0)
        let hold = WiredFixedPolicy(limit: size).ticket(size: size)
        _ = await hold.start()
        do {
            model = try await load()
        } catch {
            _ = await hold.end()
            throw error
        }
        self.hold = hold
        model?.isShared = turns.count > 1
    }

    private func load() async throws -> LoadedModel {
        await MiniCPM5.register()
        let canSee = try Models.canSee(options.model)
        // The library finds nothing in a folder that is a link.
        let folder = options.model.resolvingSymlinksInPath()
        let context =
            try await canSee
            ? VLMModelFactory.shared.load(from: folder, using: ChatTokenizerLoader())
            : LLMModelFactory.shared.load(from: folder, using: ChatTokenizerLoader())
        var mtp: MTP?
        if Models.hasMTP(options.model) {
            let layers = canSee ? MTPDrafterModelFactory.visionLanguage : .shared
            let part = try await layers.load(
                from: Models.mtpFolder(of: folder).resolvingSymlinksInPath(), using: ChatTokenizerLoader())
            mtp = try MTP(part.model, for: context.model)
        }
        // Tables of embeddings that the library left in the files. MLX counts them as if they were in memory.
        let tables = try context.model.memory().backed
        return LoadedModel(
            context: context, mtp: mtp, tables: tables, saved: savedPrompts(), options: options)
    }

    private func savedPrompts() -> SavedPrompts? {
        do {
            cacheProblem = nil
            return try SavedPrompts(for: options.model, limit: options.cacheGigabytes * 1_000_000_000)
        } catch {
            cacheProblem = error
            return nil
        }
    }

    /// Writes to disk what the model has read, so that it can go on from there after the next start: of the
    /// conversation in `request`, or of all.
    func save(_ request: ChatRequest?) async throws {
        do {
            if let cacheProblem { throw cacheProblem }
            guard let model else { return }
            let tokens = try request.map { try model.tokenize($0).tokens }
            // The last request of a loom that leaves may not have noticed yet that it is over.
            for _ in 0..<60 where tokens.map(model.isAtWork) == true {
                try await Task.sleep(for: .milliseconds(50))
            }
            let turn = await begin()
            defer { end(turn) }
            // Of one that gave way to another meanwhile, all was saved then.
            if model === self.model { try model.save(tokens) }
        } catch {
            throw CommandError("\(Loom.folderName)/cache can't be used: \(describe(error))")
        }
    }
}
