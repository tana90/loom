import Foundation
import Synchronization

/// Runs the commands of the agent, one at a time.
actor Shell {
    struct Result {
        /// What the command wrote, errors included. The middle is left out when there is too much of it.
        let output: String
        /// Nil when the command itself hasn't ended by itself, or nobody knows how it did.
        let status: Int32?
        /// The process group, when something in it still runs in the background.
        let background: pid_t?
        /// Whether what that writes comes to loom.
        var isHeard = true
    }

    /// Something that goes on in the background.
    private struct Leftover {
        let command: String
        /// Gets what it writes.
        let log: URL
        /// Brings it there. Nil once nothing can come any more.
        var reader: pid_t?
        /// How much of that the model has seen.
        var seen: UInt64 = 0
        /// How the command itself ended. Nil while it is at work.
        var status: Int32?
    }

    private static let logs = Loom.folder.appending(path: "cache/background")
    /// Where the whole output is when it is too long for the model, for a week and up to so many bytes, and
    /// where pasted pictures are.
    private static let outputs = Loom.folder.appending(path: "cache/output")
    private static let outputLimit = 10_000_000

    /// Bytes kept from each end of the output, unless more is asked for.
    private let limit: Int

    // Waiting for a command blocks its thread, which Swift's shared thread pool must not do.
    private nonisolated let queue = DispatchSerialQueue(label: "loom.shell")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    /// By process group.
    private var leftovers: [pid_t: Leftover] = [:]
    /// How long a command that may go on without the model still keeps it. Nil while the user doesn't wait
    /// for the model.
    nonisolated let patience = Mutex<Duration?>(nil)
    /// The last line that came from the command at work, for the terminal.
    nonisolated let lastLine = Mutex("")

    init(limit: Int) {
        self.limit = limit
    }

    /// What still runs in the background, with the process group of each.
    func running() -> [(group: pid_t, command: String)] {
        leftovers.filter { isRunning($0.key) }.map { ($0.key, $0.value.command) }.sorted { $0.0 < $1.0 }
    }

    /// Waits until the command itself ends, not what it leaves running in the background. When the time is
    /// up, the command is stopped, unless it `mayGoOn` in the background.
    func run(
        _ command: String, timeout: Duration, limit: Int? = nil, mayGoOn: Bool = false
    ) throws -> Result {
        let limit = limit ?? self.limit
        // Models put `echo ====` between two outputs, which zsh would take for the name of a program, and
        // write --include=*.swift without quotes, for which it wouldn't run the command at all.
        let (process, output) = try start(["/bin/zsh", "-o", "noequals", "-o", "nonomatch", "-c", command])
        defer { close(output) }
        let start = ContinuousClock.now
        var head = Data()
        var tail = Data()
        var skipped = 0
        /// All of a long output. If it can't be written, the model still gets both ends.
        var whole: (file: URL, handle: FileHandle)?
        defer { try? whole?.handle.close() }
        var status: Int32 = 0
        var hasEnded = false
        var goesOn = false
        lastLine.withLock { $0 = "" }

        while !hasEnded {
            var descriptor = pollfd(fd: output, events: Int16(POLLIN), revents: 0)
            poll(&descriptor, 1, 100)
            // Asked before the last read, so that what was written just before the end isn't lost.
            hasEnded = waitpid(process, &status, WNOHANG) == process
            if let bytes = read(output) {
                note(bytes)
                if skipped == 0, head.count + tail.count + bytes.count > 2 * limit {
                    whole = try? Self.newOutput(from: head + tail)
                }
                if skipped < Self.outputLimit, (try? whole?.handle.write(contentsOf: bytes)) == nil {
                    whole = nil
                }
                let room = limit - head.count
                head += bytes.prefix(room)
                tail += bytes.dropFirst(room)
                skipped += max(tail.count - limit, 0)
                tail = Data(tail.suffix(limit))
            } else if !hasEnded {
                // When the program has closed its output, poll doesn't wait.
                usleep(5000)
            }
            let time = ContinuousClock.now - start
            let isHurried = mayGoOn && patience.withLock { $0.map { time > $0 } ?? false }
            if !hasEnded, Task.isCancelled || isHurried || time > timeout {
                goesOn = mayGoOn && !Task.isCancelled
                if goesOn { break }
                stop(process)
                try Task.checkCancellation()
                break
            }
        }

        let isLeftRunning = goesOn || hasEnded && kill(-process, 0) == 0
        let ending = hasEnded ? exitStatus(status) : nil
        if isLeftRunning {
            let (log, reader) = try leaveReader(of: output, for: process)
            leftovers[process] = Leftover(command: command, log: log, reader: reader, status: ending)
        }
        let share = skipped < Self.outputLimit ? "all of it" : "the beginning"
        let place = whole.map { ", \(share) is in \($0.file.path)" } ?? ""
        let gap = skipped > 0 ? "\n[… \(skipped) bytes left out\(place) …]\n" : ""
        let text = String(decoding: head, as: UTF8.self) + gap + String(decoding: tail, as: UTF8.self)
        return Result(
            output: Self.plain(text), status: ending, background: isLeftRunning ? process : nil)
    }

    /// Waits until what `run` left in the background ends, until it writes `text` or can't do so any more,
    /// or until the time is up. Returns what is new in its output.
    func follow(_ group: pid_t, until text: String?, timeout: Duration) throws -> Result {
        guard let log = leftovers[group]?.log else {
            throw CommandError("nothing that this loom has started runs in the background as \(group)")
        }
        let deadline = ContinuousClock.now + timeout
        var new = Data()
        var goesOn = true
        lastLine.withLock { $0 = "" }
        while goesOn {
            goesOn = isRunning(group)
            let isHeard = isHeard(group)
            // What was written just before the end is still on its way to the file.
            if !goesOn { usleep(200_000) }
            while let bytes = read(log, from: leftovers[group]?.seen ?? 0) {
                leftovers[group]?.seen += UInt64(bytes.count)
                note(bytes)
                new = Data((new + bytes).suffix(4 * limit))
            }
            if let text, !isHeard || String(decoding: new, as: UTF8.self).contains(text) { break }
            if ContinuousClock.now > deadline || patience.withLock({ $0 != nil }) { break }
            try Task.checkCancellation()
            if goesOn { usleep(250_000) }
        }
        let status = leftovers[group]?.status
        if !goesOn { leftovers[group] = nil }
        let output = Self.plain(String(decoding: new, as: UTF8.self))
        let isCut = output.count > limit
        return Result(
            output: isCut ? "[all of it is in \(log.path)]\n…\(output.suffix(limit))" : output,
            status: status, background: goesOn ? group : nil, isHeard: isHeard(group))
    }

    /// Whether what the group writes can still come here. Once all of its output is closed or goes to a file
    /// of its own, the reader ends.
    private func isHeard(_ group: pid_t) -> Bool {
        guard let reader = leftovers[group]?.reader else { return false }
        if waitpid(reader, nil, WNOHANG) == reader { leftovers[group]?.reader = nil }
        return leftovers[group]?.reader != nil
    }

    /// Whether anything in the group still runs. Remembers how the command itself ended.
    private func isRunning(_ group: pid_t) -> Bool {
        var status: Int32 = 0
        if leftovers[group]?.status == nil, waitpid(group, &status, WNOHANG) == group {
            leftovers[group]?.status = exitStatus(status)
        }
        return kill(-group, 0) == 0
    }

    /// Without what only a terminal can show: colours, links, and the earlier states of a line that a
    /// program wrote again and again, such as how far a copy is.
    private static func plain(_ text: String) -> String {
        let codes = #/\x1B(?:\[[0-9;?]*[A-Za-z]|\][^\x07\x1B]*(?:\x07|\x1B\\))/#
        return text.replacing(codes, with: "").replacing("\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.split(separator: "\r").last ?? "" }
            .joined(separator: "\n").trimmingCharacters(in: .newlines)
    }

    /// Where a new file can be kept for a week, after the old ones were deleted.
    static func newPlace(type: String) throws -> URL {
        try FileManager.default.createDirectory(at: outputs, withIntermediateDirectories: true)
        for old in try FileManager.default.contentsOfDirectory(
            at: outputs, includingPropertiesForKeys: [.contentModificationDateKey])
        where try isOlder(old, than: 7) {
            try FileManager.default.removeItem(at: old)
        }
        return outputs.appending(path: "\(Int(Date.now.timeIntervalSince1970 * 1000)).\(type)")
    }

    /// A file for an output that begins with `head`.
    private static func newOutput(from head: Data) throws -> (file: URL, handle: FileHandle) {
        let file = try newPlace(type: "txt")
        try head.write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        return (file, handle)
    }

    /// Whether nothing was written to it for so many days.
    private static func isOlder(_ file: URL, than days: Double) throws -> Bool {
        let date = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        return date.map { $0 < .now - days * 86_400 } ?? false
    }

    private func note(_ bytes: Data) {
        let line = Self.plain(String(decoding: bytes.suffix(500), as: UTF8.self)).split(separator: "\n").last
        guard let line = line?.trimmingCharacters(in: .whitespaces), !line.isEmpty else { return }
        lastLine.withLock { $0 = line }
    }

    /// A program in the background fails when it writes and nobody reads any more, also after loom has
    /// ended. A web server that logs its requests would give empty answers. So its output goes to a file.
    private func leaveReader(of output: Int32, for group: pid_t) throws -> (log: URL, reader: pid_t) {
        // cat ends when there is nothing to read yet, unless it has to wait for it.
        _ = fcntl(output, F_SETFL, 0)
        try FileManager.default.createDirectory(at: Self.logs, withIntermediateDirectories: true)
        for name in try FileManager.default.contentsOfDirectory(atPath: Self.logs.path) {
            // Those of programs that have ended, once no other loom can still want to read them.
            let file = Self.logs.appending(path: name)
            guard let old = pid_t(name.prefix { $0.isNumber }), leftovers[old] == nil, kill(-old, 0) != 0,
                try Self.isOlder(file, than: 1)
            else { continue }
            try FileManager.default.removeItem(at: file)
        }
        let log = Self.logs.appending(path: "\(group).log")
        let reader = ["/bin/zsh", "-c", "exec cat > \"$1\" 2> /dev/null", "zsh", log.path]
        let (process, end) = try start(reader, input: output)
        close(end)
        return (log, process)
    }

    /// What the file has after its first `count` bytes. Nil when that is nothing, or there is no file yet.
    private func read(_ file: URL, from count: UInt64) -> Data? {
        let handle = try? FileHandle(forReadingFrom: file)
        defer { try? handle?.close() }
        guard (try? handle?.seek(toOffset: count)) != nil else { return nil }
        let bytes = try? handle?.read(upToCount: 1 << 20)
        return bytes?.isEmpty == false ? bytes : nil
    }

    private func start(
        _ arguments: [String], input: Int32? = nil
    ) throws -> (process: pid_t, output: Int32) {
        var ends: [Int32] = [0, 0]
        try Self.check(pipe(&ends) == 0 ? 0 : errno)
        defer { close(ends[1]) }
        // Reading must not wait for a program that keeps the pipe open in the background.
        _ = fcntl(ends[0], F_SETFL, O_NONBLOCK)
        do {
            return (try Self.spawn(arguments, input: input, output: ends[1]), ends[0])
        } catch {
            close(ends[0])
            throw error
        }
    }

    /// Starts a program in a session of its own. Without the terminal it can't wait for a password there, and
    /// everything it starts can be stopped with it.
    static func spawn(_ arguments: [String], input: Int32? = nil, output: Int32) throws -> pid_t {
        var files: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&files)
        defer { posix_spawn_file_actions_destroy(&files) }
        if let input {
            posix_spawn_file_actions_adddup2(&files, input, STDIN_FILENO)
        } else {
            posix_spawn_file_actions_addopen(&files, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        }
        posix_spawn_file_actions_adddup2(&files, output, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&files, output, STDERR_FILENO)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // The program would inherit that this thread blocks every signal, and couldn't be stopped politely.
        var blocked = sigset_t()
        sigemptyset(&blocked)
        posix_spawnattr_setsigmask(&attributes, &blocked)
        let flags = POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT
        posix_spawnattr_setflags(&attributes, Int16(flags))

        var process: pid_t = 0
        let words = arguments.map { strdup($0) } + [nil]
        defer { words.forEach { free($0) } }
        try check(posix_spawn(&process, arguments[0], &files, &attributes, words, environ))
        return process
    }

    private static func check(_ code: Int32) throws {
        guard code == 0 else {
            let reason = String(cString: strerror(code))
            throw CommandError("could not start the command: \(reason)")
        }
    }

    private func read(_ output: Int32) -> Data? {
        var bytes = [UInt8](repeating: 0, count: 64 * 1024)
        let count = Darwin.read(output, &bytes, bytes.count)
        return count > 0 ? Data(bytes.prefix(count)) : nil
    }

    private func stop(_ process: pid_t) {
        kill(-process, SIGTERM)
        for _ in 0..<20 where waitpid(process, nil, WNOHANG) == 0 { usleep(100_000) }
        // Whatever is left of the group didn't listen.
        kill(-process, SIGKILL)
        waitpid(process, nil, 0)
    }

    /// As shells give it: the exit code, or 128 and the signal that ended the program.
    private func exitStatus(_ status: Int32) -> Int32 {
        let signal = status & 0x7F
        return signal == 0 ? (status >> 8) & 0xFF : 128 + signal
    }
}
