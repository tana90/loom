import Foundation

/// Where `loom agent` shows what it does and asks the user: its window, or plain lines when it was started
/// for a single request.
@MainActor
enum Terminal {
    enum Answer {
        case yes
        /// With what the user wants instead, if they wrote it.
        case no(String)

        init(_ text: String) {
            switch text.lowercased() {
            case "", "y", "yes": self = .yes
            case "n", "no": self = .no("")
            default: self = .no(text)
            }
        }
    }

    static var window: Window?
    /// Whether to ask before everything that changes something, and not only before what may be dangerous.
    static var isManual: Bool { window?.isManual == true }
    /// Whether someone is there to answer.
    static let isInteractive = isatty(STDIN_FILENO) == 1
    private static let hasColors = isatty(STDOUT_FILENO) == 1 && isatty(STDERR_FILENO) == 1
    /// Whether what the model writes goes to a program or a file. For those only its last answer counts.
    private static let isPiped = isatty(STDOUT_FILENO) != 1

    private static var isAtLineStart = true
    /// What the model has just written for a program, while it isn't clear yet whether that is its answer.
    private static var held = ""

    /// Asks before something dangerous is done. Throws when the user stops the work instead.
    static func confirm(_ question: String) async throws -> Answer {
        if let window { return try await window.confirm(question) }
        guard isInteractive else {
            throw CommandError("not done, as nobody is here to give permission for it")
        }
        startLine()
        // Keys that were pressed before the question are no answer to it.
        tcflush(STDIN_FILENO, TCIFLUSH)
        write("  \(question) [Y/n] ", to: .standardError)
        var line = [UInt8](repeating: 0, count: 1024)
        let count = read(STDIN_FILENO, &line, line.count)
        guard count > 0 else {
            write("\n", to: .standardError)
            throw CancellationError()
        }
        let text = String(decoding: line.prefix(count), as: UTF8.self)
        return Answer(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Shows what the model writes.
    static func show(_ text: String) {
        if let window { return window.write(text) }
        guard let last = text.last else { return }
        hidePanel()
        if isPiped { held += plain(text) } else { write(plain(text)) }
        isAtLineStart = last.isNewline
    }

    private static func plain(_ text: String) -> String {
        text.replacing(#/[\x00-\x08\x0B-\x1F\x7F]/#, with: "")
    }

    /// Shows what the model thinks. Plain lines are for its reply alone.
    static func think(_ text: String) { window?.think(text) }

    /// Shows something that the agent does.
    static func step(_ action: String, _ object: String) { show(Line.step(action, object)) }

    /// Shows what came of the step.
    static func result(_ text: String, _ style: Style = .dim) { show(Line.result(text, style)) }

    static func note(_ text: String, _ style: Style = .dim) { show(Line.note(text, style)) }

    /// Ends the work with the model's answer, and shows how it went.
    static func finish(_ answer: String, _ summary: String) {
        if let window { return window.summary = summary }
        if isPiped {
            (held, isAtLineStart) = ("", true)
            write("\(plain(answer))\n")
        }
        note(summary)
    }

    /// Ends the work without an answer.
    static func giveUp() { show([Line]()) }

    static func show(_ lines: [Line]) {
        startLine()
        if let window { return window.add(lines) }
        hidePanel()
        // More follows, so this was only said on the way.
        write(held, to: .standardError)
        held = ""
        for line in lines {
            let cells = line.lead + line.text
            write("\(hasColors ? cells.escaped : cells.string)\n", to: .standardError)
        }
    }

    /// Keeps `status` below the text while `work` goes on.
    static func showing<Value>(
        _ status: @escaping @MainActor () -> String?, during work: () async throws -> Value
    ) async rethrows -> Value {
        // Work that takes all night must not stop because this Mac falls asleep. A question to the user may
        // wait asleep.
        let awake = ProcessInfo.processInfo.beginActivity(
            options: .idleSystemSleepDisabled, reason: "loom agent")
        defer { ProcessInfo.processInfo.endActivity(awake) }
        if let window {
            window.status = status
            defer { window.status = nil }
            return try await work()
        }
        guard isatty(STDERR_FILENO) == 1 else { return try await work() }
        let updates = Task {
            while true {
                try await Task.sleep(for: .milliseconds(200))
                try Task.checkCancellation()
                guard let status = status() else { continue }
                startLine()
                showPanel([[Cell](status, .dim).escaped])
            }
        }
        defer {
            updates.cancel()
            hidePanel()
        }
        return try await work()
    }

    /// Runs `work`, which the user can stop.
    static func interruptible(_ work: @escaping @MainActor () async throws -> Void) async throws {
        let task = Task { try await work() }
        if let window {
            window.stop = { task.cancel() }
            return try await task.value
        }
        // Ctrl-C would end loom. Unlike an ignored signal, one with a handler also ends the wait for an
        // answer.
        signal(SIGINT) { _ in }
        siginterrupt(SIGINT, 1)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT)
        interrupt.setEventHandler { @Sendable in task.cancel() }
        interrupt.resume()
        defer {
            interrupt.cancel()
            signal(SIGINT, SIG_DFL)
        }
        try await task.value
    }

    /// Ends what the model writes.
    static func startLine() {
        if let window { return window.endReply() }
        if !isAtLineStart { show("\n") }
    }

    private static func write(_ text: String, to output: FileHandle = .standardOutput) {
        output.write(Data(text.utf8))
    }
}
