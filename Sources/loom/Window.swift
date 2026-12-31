import AppKit

/// The window of `loom agent`, which takes the whole terminal: the conversation, and below it a box to write
/// in, also while the model works.
@MainActor
final class Window {
    struct Command {
        /// What follows the name. The box completes it.
        enum Argument {
            case folder
            case name(among: @MainActor () -> [String])
            /// The user makes it up.
            case text
        }

        let name: String
        let help: String
        var argument: Argument?
        /// What else it can be called, with or without a slash.
        var aliases: [String] = []
    }

    /// Something to pick from the list above the box.
    private struct Choice {
        let text: String
        var help = ""
    }

    /// What the model is writing.
    private struct Reply {
        /// The line that isn't finished yet.
        var line = ""
        var isFirst = true
        /// Colors the block of code that the line is in, if it is in one.
        var code: Syntax?
        /// Whether that line is the last one in the window.
        var isShown = false
    }

    /// A place in the conversation.
    private struct Place: Comparable {
        let row: Int
        let column: Int

        static func < (one: Place, other: Place) -> Bool {
            (one.row, one.column) < (other.row, other.column)
        }
    }

    private static let tips = "/ commands · @ files · shift-tab manual/auto · esc stops"
    private static let farewell = "ctrl-c again leaves"
    private static let listHeight = 8
    /// From here on the context stands out, because soon the conversation gets shortened.
    private static let nearlyFull = 0.8
    /// An empty one and the one that says what goes on.
    private static let rowsAboveWaiting = 2
    private static let spinner = Array("⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏")
    private static let units = Duration.UnitsFormatStyle.units(allowed: [.minutes, .seconds], width: .narrow)

    /// How the last work went.
    var summary = ""
    /// Says what goes on right now.
    var status: (() -> String?)?
    /// Stops the work.
    var stop: (() -> Void)?
    /// Learns that the user has written something in the middle of the work, and whether they want the model
    /// to drop what it does for that.
    var onAside: ((_ isUrgent: Bool) -> Void)?

    /// Where the names of files begin.
    var folder: URL

    var model: String
    var effort = Effort.high
    /// What the conversation is called, here and in the bar or the tab of the terminal.
    var title = "" {
        didSet {
            // A control character would end the name early, and the terminal obey what follows.
            let name = String(title.unicodeScalars.filter { $0.properties.generalCategory != .control })
            Self.send("\u{1B}]0;\(name)\u{07}")
        }
    }
    /// Whether the user wants to be asked before everything that changes something.
    private(set) var isManual = true
    private let commands: [Command]
    /// How full the context is, up to 1.
    private let fullness: () -> Double

    private var lines: [Line] = []
    /// `lines` as they are shown at this size.
    private var rows: [Row] = []
    private var size = (columns: 0, rows: 0)
    private var viewHeight = 1
    /// The first row in view, after the user has scrolled up. Otherwise the end is in view.
    private var top: Int?
    private var selection: (from: Place, to: Place)?
    private var pressed: Place?

    private var reply: Reply?
    /// While the model thinks, which the last line then shows: when it began, and when it last wrote.
    private var thinking: (start: ContinuousClock.Instant, last: ContinuousClock.Instant)?

    private var draft = Draft()
    /// What the user may want to write next, until they send something. The box offers to complete it.
    var suggestions: [String] = [] {
        didSet {
            suggested = 0
            update()
        }
    }
    /// The one of `completions` that the box shows.
    private var suggested = 0
    private var choices: [Choice] = []
    private var chosen = 0
    /// The answers to the open question, if it has some to choose from.
    private var options: [Choice] = []
    private var history: [String] = []
    /// The place in `history` that the draft was brought back from, and what was in the box before.
    private var recalled: (index: Int, unsent: Draft)?
    /// Written while the model was working.
    private var queue: [String] = []
    /// Put aside by the user, to write something else first.
    private var stash: Draft?
    /// How many of the rows below the conversation have no room, from the first one.
    private var hiddenRows = 0
    /// Shown below the box until the next key.
    private var hint: String?

    /// Whoever waits for the user to write something. Gets nil when they leave.
    private var reader: CheckedContinuation<String?, Never>?
    /// Whoever waits for an answer. Gets nil when the user stops the work instead.
    private var asker: CheckedContinuation<String?, Never>?
    private var questionStart = ContinuousClock.now
    /// Whether the user wants to leave as soon as the work has stopped.
    private var isLeaving = false

    /// When the work began. Nil when there is none.
    private var start: ContinuousClock.Instant?
    private var clock: Task<Void, Never>?
    private var drawing: Task<Void, Never>?
    private var resizes: (any DispatchSourceSignal)?
    private var isOpen = false
    /// What the terminal shows, row by row, and what put the cursor in its place.
    private var shown: (rows: [String], cursor: String) = ([], "")

    init(model: String, folder: URL, commands: [Command], fullness: @escaping () -> Double) {
        self.model = model
        self.folder = folder
        self.commands = commands
        self.fullness = fullness
    }

    // MARK: - Terminal

    // The terminal also keeps its own title meanwhile, if it can.
    private static let entering =
        "\u{1B}[22;0t\u{1B}[?1049h\u{1B}[?7l\u{1B}[?2004h\u{1B}[?1002h\u{1B}[?1006h"
    private static let askingBackground = "\u{1B}]11;?\u{07}"
    private nonisolated static let leaving: StaticString =
        "\u{1B}[?1006l\u{1B}[?1002l\u{1B}[?2004l\u{1B}[?7h\u{1B}[?25h\u{1B}[?1049l\u{1B}]0;\u{07}\u{1B}[23;0t"
    /// How the terminal was set before the window.
    private nonisolated static let settings = {
        var settings = termios()
        tcgetattr(STDIN_FILENO, &settings)
        return settings
    }()

    func open() {
        // Without it, the system doesn't know how wide characters outside ASCII are.
        setlocale(LC_CTYPE, "UTF-8")
        var settings = Self.settings
        settings.c_lflag &= ~tcflag_t(ECHO | ICANON | IEXTEN | ISIG)
        settings.c_iflag &= ~tcflag_t(IXON | ICRNL)
        tcsetattr(STDIN_FILENO, TCSANOW, &settings)
        Self.send(Self.entering + Self.askingBackground)
        // Should loom crash or be stopped from outside, the terminal has to stay usable.
        for number in [SIGABRT, SIGBUS, SIGILL, SIGSEGV, SIGTERM, SIGTRAP] {
            signal(number) { number in
                Window.restoreTerminal()
                signal(number, SIG_DFL)
                raise(number)
            }
        }

        // A closed terminal ends the keys, so the agent leaves as with ctrl-d.
        signal(SIGHUP) { _ in forgetTerminal() }

        let (keys, continuation) = AsyncStream.makeStream(of: Key.self)
        // Waiting for a key blocks the thread, and the user may write while the model works.
        Thread.detachNewThread {
            var keyboard = Keyboard()
            while let key = keyboard.next() { continuation.yield(key) }
            continuation.finish()
        }
        let resizes = DispatchSource.makeSignalSource(signal: SIGWINCH)
        resizes.setEventHandler { @Sendable in continuation.yield(.redraw) }
        resizes.activate()
        self.resizes = resizes
        Task {
            for await key in keys { handle(key) }
            leave()
        }
        (isOpen, size) = (true, Self.currentSize())
        clear()
    }

    /// Gives the terminal back and leaves the conversation in it.
    func close() {
        isOpen = false
        Self.restoreTerminal()
        guard !history.isEmpty else { return }
        let text = rows.map { $0.cells.escaped + "\n" }.joined()
        Self.send(text)
    }

    /// A closed terminal takes nothing any more, sometimes before its signal has come. Then nobody is there
    /// to read it, and `write(_:)` would crash loom, which still has something to save.
    private static func send(_ text: String) {
        try? FileHandle.standardOutput.write(contentsOf: Data(text.utf8))
    }

    private nonisolated static func restoreTerminal() {
        _ = Darwin.write(STDOUT_FILENO, leaving.utf8Start, leaving.utf8CodeUnitCount)
        var settings = settings
        tcsetattr(STDIN_FILENO, TCSANOW, &settings)
    }

    // MARK: - Conversation

    /// Waits for what the user writes. Returns nil when they leave.
    func ask() async -> String? {
        clock?.cancel()
        (start, stop) = (nil, nil)
        update()
        if isLeaving { return nil }
        let text = queue.isEmpty ? await withCheckedContinuation { reader = $0 } : queue.removeFirst()
        guard let text else { return nil }
        start = .now
        clock = Task {
            while !Task.isCancelled {
                // Nothing else tells that the model went from thinking to writing a call.
                if let thinking, ContinuousClock.now - thinking.last > .seconds(1) { endThought() }
                update()
                // Only cancellation cuts the sleep short, and the loop checks for it.
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        add(Line.request(text))
        return text
    }

    /// Asks before something dangerous is done. Throws when the user stops the work instead.
    func confirm(_ question: String) async throws -> Terminal.Answer {
        add(Line.result(question, .yellow))
        let unsent = (draft, recalled)
        (draft, recalled, choices, top) = (Draft(), nil, [], nil)
        questionStart = .now
        let text = await withCheckedContinuation { asker = $0 }
        (draft, recalled) = unsent
        update()
        guard let text else { throw CancellationError() }
        let answer = Terminal.Answer(text)
        switch answer {
        case .yes: add(Line.result("yes", .green))
        case .no(let wish): add(wish.isEmpty ? Line.result("no", .red) : Line.request(wish))
        }
        return answer
    }

    /// Has the user choose one of `answers`, or write another one. Throws when they stop the work instead.
    func choose(among answers: [String]) async throws -> String {
        let unsent = (draft, recalled)
        options = zip("abcdefghijklmnopqrstuvwxyz", answers).map { Choice(text: "\($0)  \($1)") }
        (draft, recalled, choices, chosen, top) = (Draft(), nil, options, 0, nil)
        questionStart = .now
        update()
        let text = await withCheckedContinuation { asker = $0 }
        let index = options.firstIndex { $0.text == text }
        (draft, recalled) = unsent
        (options, choices) = ([], [])
        update()
        guard let text else { throw CancellationError() }
        let answer = index.map { answers[$0] } ?? text
        add(Line.request(answer, isAnswer: true))
        return answer
    }

    func add(_ new: [Line]) {
        for line in new {
            // A thought stands right above what it led to.
            if let last = lines.last, last.source != line.source, last.source != .thought {
                append(Line(source: line.source))
            }
            append(line)
        }
        update()
    }

    /// Adds to what the model is writing.
    func write(_ text: String) {
        var reply = reply ?? Reply()
        let parts = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        for (index, part) in parts.enumerated() {
            if index > 0 {
                if let fence = reply.line.fence {
                    reply.code = reply.code == nil ? Syntax(fence) : nil
                } else if let cells = reply.code?.cells(of: reply.line), reply.isShown {
                    removeLast()
                    add([Line.code(cells, isFirst: reply.isFirst)])
                }
                if reply.isShown { reply.isFirst = false }
                (reply.line, reply.isShown) = ("", false)
            }
            reply.line += part
            if reply.isShown { removeLast() }
            // Neither the marks around code nor the blank lines before a reply are of use.
            reply.isShown =
                reply.line.fence == nil && !(reply.isFirst && reply.line.allSatisfy(\.isWhitespace))
            if reply.isShown {
                let cells = reply.code?.cells(ofUnfinished: reply.line)
                add([
                    cells.map { Line.code($0, isFirst: reply.isFirst) }
                        ?? Line.reply(reply.line, isFirst: reply.isFirst)
                ])
            }
        }
        self.reply = reply
    }

    /// Adds to what the model is thinking.
    func think(_ text: String) {
        var text = text[...]
        if thinking == nil {
            text = text.drop(while: \.isWhitespace)
            if text.isEmpty { return }
            add([Line.thought("thinking")])
        }
        thinking = (thinking?.start ?? .now, .now)
        let (index, width) = (lines.count - 1, size.columns - 1)
        let isOpen = lines[index].isOpen
        let parts = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        for (number, part) in parts.enumerated() {
            var line = Line(source: .thought, lead: [Cell]("  "), indent: 2)
            if number == 0, let unfinished = lines[index].details.popLast() {
                line = unfinished
                if isOpen { rows.removeLast(line.rows(in: width).count) }
            }
            line.text += [Cell](part, .dim)
            lines[index].details.append(line)
            if isOpen { rows += line.rows(in: width) }
        }
        update()
    }

    private func endThought() {
        guard let thinking, let thought = lines.last else { return }
        self.thinking = nil
        removeLast()
        var details = thought.details
        while let last = details.last, last.text.allSatisfy(\.isSpace) { details.removeLast() }
        let time = max(thinking.last - thinking.start, .seconds(1))
        append(Line.thought("thought for \(time.formatted(Self.units))", details, isOpen: thought.isOpen))
    }

    func endReply() {
        endThought()
        reply = nil
        while let last = lines.last, last.source == .model, last.text.allSatisfy(\.isSpace) { removeLast() }
    }

    /// Empties the window.
    func clear() {
        (lines, rows, top, selection, summary) = ([], [], nil, nil, "")
        add([Line(source: .loom, lead: [Cell]("  "), text: [Cell]("loom", [.bold, .accent]))])
        add(Line.note("\(model)\n\(folderName)"))
    }

    private var folderName: String { (folder.path as NSString).abbreviatingWithTildeInPath }

    private func append(_ line: Line) {
        lines.append(line)
        rows += line.rows(in: size.columns - 1)
    }

    private func removeLast() {
        rows.removeLast(lines.removeLast().rows(in: size.columns - 1).count)
    }

    // MARK: - Keys

    private func handle(_ key: Key) {
        defer { update() }
        if case .background(let isLight) = key {
            Style.isOnLight = isLight
            return
        }
        let hint = hint
        if key != .release, key != .redraw { self.hint = nil }
        switch key {
        case .press(_, 0) where heading != nil:
            (selection, pressed) = (nil, nil)
            if let heading { scroll(to: heading) }
        case .press(let column, let row):
            selection = nil
            pressed = row < viewHeight ? place(column: column, row: row) : nil
            if pressed == nil { click(onWaiting: row - viewHeight + hiddenRows - Self.rowsAboveWaiting) }
        case .drag(let column, let row):
            guard let pressed else { break }
            if row <= 0 { scroll(by: -1) }
            if row >= viewHeight - 1 { scroll(by: 1) }
            selection = (pressed, place(column: column, row: row))
        case .release:
            if selection != nil { copySelection() } else if let pressed { toggleThought(at: pressed.row) }
        case .scroll(let count): scroll(by: count)
        case .pageUp: scroll(by: 1 - viewHeight)
        case .pageDown: scroll(by: viewHeight - 1)
        case .redraw:
            shown = ([], "")
            // The user may have switched between light and dark since.
            Self.send(Self.askingBackground)
        case .up where !choices.isEmpty: chosen = max(chosen - 1, 0)
        case .down where !choices.isEmpty: chosen = min(chosen + 1, choices.count - 1)
        case .down where completions.count > 1 && recalled == nil:
            suggested = (suggested + 1) % completions.count
        case .tab where !choices.isEmpty && asker == nil: pick(isLast: false)
        case .tab where completion != nil, .right where completion != nil: draft.insert(completion ?? "")
        case .backTab: isManual.toggle()
        case .now where asker == nil: if waiting.isEmpty { swapStash() } else { onAside?(true) }
        case .enter where !choices.isEmpty: pick(isLast: true)
        case .escape where !choices.isEmpty && asker == nil: choices = []
        case .up: if !draft.move(rows: -1, in: boxWidth) { recall(-1) }
        case .down: if !draft.move(rows: 1, in: boxWidth) { recall(1) }
        case .enter: send()
        case .escape where top != nil: top = nil
        case .escape where completion != nil: suggestions = []
        case .escape: if !interrupt() { selection = nil }
        case .interrupt:
            if interrupt() { break }
            if !draft.isEmpty {
                (draft, choices) = (Draft(), [])
            } else if hint == Self.farewell {
                leave()
            } else {
                self.hint = Self.farewell
            }
        case .leave where draft.isEmpty: leave()
        case .text(let text):
            draft.insert(droppedFiles(in: text) ?? text)
            findChoices()
        case .paste:
            pastePicture()
            findChoices()
        default:
            draft.apply(key)
            findChoices()
        }
    }

    /// What to write for files that were dragged into the window. The terminal sends their paths as a shell
    /// takes them. Nil for any other text.
    private func droppedFiles(in text: String) -> String? {
        guard text.count > 1, let first = text.first, "/'\"".contains(first) else { return nil }
        let paths = text.matches(of: #/(?:\\.|'[^']*'|"[^"]*"|[^ \t\n\\'"])+/#).map {
            String($0.output).replacing(#/\\(.)|'([^']*)'|"([^"]*)"/#) {
                $0.1 ?? $0.2 ?? $0.3 ?? ""
            }
        }
        let areFiles = paths.allSatisfy { $0.hasPrefix("/") && FileManager.default.fileExists(atPath: $0) }
        guard areFiles, let path = paths.first else { return nil }
        if case .folder? = commandWithArgument?.command.argument { return path }
        return mention(of: paths)
    }

    private func mention(of paths: [String]) -> String {
        // Between backticks it is clear where a name with spaces ends.
        (draft.word.isEmpty ? "" : " ") + paths.map { "`\($0)` " }.joined()
    }

    /// Writes the path of the picture in the clipboard, which becomes a file for that. The terminal itself
    /// pastes only text.
    private func pastePicture() {
        let clipboard = NSPasteboard.general
        // With a file from the Finder there can also be a picture, but only of its icon.
        let files = clipboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        if let files = files as? [URL], !files.isEmpty {
            return draft.insert(mention(of: files.map(\.path)))
        }
        let png = clipboard.data(forType: .png)
        guard let picture = png ?? clipboard.data(forType: .tiff) else {
            hint = "there is no picture in the clipboard"
            return
        }
        do {
            let file = try Shell.keep(picture, type: png == nil ? "tiff" : "png")
            draft.insert(mention(of: [file.path]))
        } catch {
            hint = "the picture can't be kept: \(describe(error))"
        }
    }

    private func send() {
        var text = draft.string.trimmingCharacters(in: .whitespacesAndNewlines)
        // A question with answers to choose from needs one.
        if asker != nil, text.isEmpty, !options.isEmpty { return }
        if let asker {
            // An Enter this early was meant for what the user was writing, and could allow something.
            if ContinuousClock.now - questionStart < .milliseconds(500) { return }
            self.asker = nil
            return asker.resume(returning: text)
        }
        // A command that needs more than its name opens its list. If that is empty, the agent says why.
        if text.isEmpty || openList() { return }
        let word = String(text.lowercased().trimmingPrefix("/"))
        if let command = commands.first(where: { $0.aliases.contains(word) }) { text = command.name }
        history.append(text)
        (draft, recalled, top, selection) = (stash ?? Draft(), nil, nil, nil)
        (stash, suggestions) = (nil, [])
        if let reader {
            self.reader = nil
            reader.resume(returning: text)
        } else {
            queue.append(text)
            if !waiting.isEmpty { onAside?(false) }
        }
    }

    /// What the model can get in the middle of its work. A command waits for the end, and so does what the
    /// user wrote after it.
    private var waiting: ArraySlice<String> { queue.prefix { !isCommand($0) } }

    /// Whether the user has already written what comes next.
    var hasNext: Bool { !queue.isEmpty }

    func takeAsides() -> [String] {
        let texts = Array(waiting)
        queue.removeFirst(texts.count)
        for text in texts { add(Line.request(text)) }
        return texts
    }

    /// Puts aside what is in the box, and brings back what was put aside before.
    private func swapStash() {
        let draft = draft
        self.draft = stash ?? Draft()
        stash = draft.isEmpty ? nil : draft
        (recalled, choices) = (nil, [])
    }

    /// For a click on one of the lines that wait above the box.
    private func click(onWaiting index: Int) {
        if waiting.indices.contains(index) { onAside?(true) }
        let place = index - queue.count - (stash == nil ? 0 : 1)
        if completions.count > 1, completions.indices.contains(place) {
            draft = Draft(completions[place].text)
        } else if index == queue.count, stash != nil {
            swapStash()
        }
    }

    /// The suggestions that begin with what is in the box, and what each has after that.
    private var completions: [(text: String, rest: String)] {
        guard asker == nil, choices.isEmpty else { return [] }
        return suggestions.compactMap { text in draft.rest(of: text).map { (text, $0) } }
    }

    /// What Tab puts into the box.
    private var completion: String? {
        let all = completions
        return all.indices.contains(suggested) ? all[suggested].rest : all.first?.rest
    }

    private func isCommand(_ text: String) -> Bool {
        commands.contains { text == $0.name || text.hasPrefix("\($0.name) ") }
    }

    /// Returns false when there is nothing to stop.
    private func interrupt() -> Bool {
        if let asker {
            self.asker = nil
            asker.resume(returning: nil)
        } else if let stop {
            stop()
        } else {
            return false
        }
        return true
    }

    private func leave() {
        isLeaving = true
        if let reader {
            self.reader = nil
            reader.resume(returning: nil)
        } else {
            _ = interrupt()
        }
    }

    /// Brings back something that the user wrote earlier, or at the end what was in the box before.
    private func recall(_ step: Int) {
        let index = (recalled?.index ?? history.count) + step
        guard history.indices.contains(index) || recalled != nil && index == history.count else { return }
        let unsent = recalled?.unsent ?? draft
        recalled = index == history.count ? nil : (index, unsent)
        draft = recalled == nil ? unsent : Draft(history[index])
    }

    // MARK: - Choices

    private func findChoices() {
        let word = draft.word
        (chosen, suggested) = (0, 0)
        choices = []
        guard asker == nil else {
            // A letter alone marks the answer that it stands for. More than that is an answer of its own.
            let text = draft.string.lowercased()
            if let index = options.firstIndex(where: { text.isEmpty || $0.text.prefix(1) == text }) {
                (choices, chosen) = (options, index)
            }
            return
        }
        if let (command, text) = commandWithArgument {
            choices = arguments(of: command, from: text)
        } else if word.hasPrefix("@") {
            choices = files(from: String(word.dropFirst()))
        } else if word.hasPrefix("/"), word == draft.string {
            choices = commands.filter { $0.name.hasPrefix(word) }.map { Choice(text: $0.name, help: $0.help) }
        }
    }

    /// The command in the box that takes something more, and what is written of that. It may have spaces.
    private var commandWithArgument: (command: Command, text: String)? {
        commands.first { $0.argument != nil && draft.string.hasPrefix("\($0.name) ") }
            .map { ($0, String(draft.string.dropFirst($0.name.count + 1))) }
    }

    private func arguments(of command: Command, from text: String) -> [Choice] {
        switch command.argument {
        case .folder: folders(from: text)
        case .name(let names):
            names().filter { text.isEmpty || $0.localizedCaseInsensitiveContains(text) }
                .map { Choice(text: $0) }
        case .text, nil: []
        }
    }

    private func folders(from path: String) -> [Choice] {
        let found = files(from: path).filter { $0.text.hasSuffix("/") }
        if path.isEmpty {
            return [Choice(text: "~/", help: "home"), Choice(text: "../", help: "one folder up")] + found
        }
        // Enter takes the first one, and after a slash that has to be the folder that is already there.
        return (path.hasSuffix("/") ? [Choice(text: path, help: "this folder")] : []) + found
    }

    /// Files and folders whose path begins with `path`.
    private func files(from path: String) -> [Choice] {
        let parent = String(path[..<(path.lastIndex(of: "/").map(path.index(after:)) ?? path.startIndex)])
        let name = path.dropFirst(parent.count)
        let place = URL(filePath: (parent as NSString).expandingTildeInPath, relativeTo: folder)
        // A folder that can't be read has nothing to offer.
        let found = try? FileManager.default.contentsOfDirectory(
            at: parent.isEmpty ? folder : place, includingPropertiesForKeys: nil,
            options: name.hasPrefix(".") ? [] : .skipsHiddenFiles)
        return (found ?? [])
            .filter { $0.lastPathComponent.lowercased().hasPrefix(name.lowercased()) }
            .map { Choice(text: parent + $0.lastPathComponent + ($0.hasDirectoryPath ? "/" : "")) }
            .sorted { $0.text.localizedStandardCompare($1.text) == .orderedAscending }
    }

    /// Puts the choice in the box. Tab goes on inside a folder, Enter takes the folder itself.
    private func pick(isLast: Bool) {
        let text = choices[chosen].text
        if let asker {
            // As for any other answer: this early it was meant for something else.
            if ContinuousClock.now - questionStart < .milliseconds(500) { return }
            self.asker = nil
            return asker.resume(returning: text)
        }
        choices = []
        if let (command, _) = commandWithArgument {
            draft = Draft("\(command.name) \(text)")
            if isLast { send() } else { findChoices() }
        } else if draft.word.hasPrefix("@") {
            let goesOn = !isLast && text.hasSuffix("/")
            draft.replaceWord(with: goesOn ? "@\(text)" : "\(text) ")
            if goesOn { findChoices() }
        } else {
            draft = Draft(text)
            if !openList(), isLast { send() }
        }
    }

    /// Shows what the command in the box can be followed by. Returns false when there is nothing to choose.
    private func openList() -> Bool {
        let name = draft.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let argument = commands.first(where: { $0.name == name })?.argument else { return false }
        draft = Draft("\(name) ")
        findChoices()
        if case .text = argument { return true }
        return !choices.isEmpty
    }

    // MARK: - Scrolling and selecting

    private var lastTop: Int { max(rows.count - viewHeight, 0) }
    private var firstRow: Int { min(top ?? lastTop, lastTop) }

    private func scroll(by count: Int) { scroll(to: max(firstRow + count, 0)) }

    private func scroll(to row: Int) { top = row < lastTop ? row : nil }

    /// Where the message begins that led to what is at the top of the view. Nil when it is there itself, and
    /// when there is little room.
    private var heading: Int? {
        guard viewHeight > 4, rows.indices.contains(firstRow), !rows[firstRow].isHeading else { return nil }
        return rows[..<firstRow].lastIndex(where: \.isHeading)
    }

    /// The first row of the message that begins at `index`, with a sign if it goes on.
    private func headingRow(_ index: Int) -> [Cell] {
        let (cells, width) = (rows[index].cells, size.columns - 1)
        guard rows.indices.contains(index + 1), !rows[index + 1].isHeading,
            rows[index + 1].cells.first?.style.contains(.band) == true,
            let end = cells.lastIndex(where: { !$0.isSpace })
        else { return cells }
        return (Array(cells[...end]).cut(to: width - 2) + [Cell](" …")).padded(to: width)
            .map { Cell($0.character, $0.style.union(.band)) }
    }

    /// Shows or hides the thought that this row belongs to, if it is part of one.
    private func toggleThought(at row: Int) {
        var first = 0
        for (index, line) in lines.enumerated() {
            let old = first..<first + line.rows(in: size.columns - 1).count
            first = old.upperBound
            guard old.contains(row) else { continue }
            guard !line.details.isEmpty else { return }
            let view = firstRow
            let new = Line.thought(line.text.string, line.details, isOpen: !line.isOpen)
            lines[index] = new
            rows.replaceSubrange(old, with: new.rows(in: size.columns - 1))
            // What is still being written stays in view at its end, anything else where it was clicked.
            let isWritten = thinking != nil && index == lines.count - 1
            if !(isWritten && top == nil) { scroll(to: min(view, old.lowerBound)) }
            return
        }
    }

    private func place(column: Int, row: Int) -> Place {
        Place(row: firstRow + min(max(row, 0), viewHeight - 1), column: column)
    }

    /// A row of the conversation, with the selected part marked.
    private func marked(_ index: Int) -> [Cell] {
        guard let selection else { return rows[index].cells }
        let (first, last) = (min(selection.from, selection.to), max(selection.from, selection.to))
        guard (first.row...last.row).contains(index) else { return rows[index].cells }
        // The first two columns are only a margin.
        let start = index == first.row ? max(first.column, 2) : 2
        let end = index == last.row ? last.column : .max
        var column = 0
        return rows[index].cells.map { cell in
            defer { column += cell.width }
            return start <= column && column <= end ? Cell(cell.character, cell.style.union(.selected)) : cell
        }
    }

    private func copySelection() {
        guard let selection else { return }
        let indices = min(selection.from, selection.to).row...max(selection.from, selection.to).row
        var text = ""
        for index in indices where rows.indices.contains(index) {
            let part = marked(index).filter { $0.style.contains(.selected) }.string
            if index > indices.lowerBound { text += rows[index].joint }
            text += part.replacing(#/ +$/#, with: "")
        }
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        hint = "copied"
    }

    // MARK: - Drawing

    private static func currentSize() -> (columns: Int, rows: Int) {
        var size = winsize()
        guard ioctl(STDOUT_FILENO, TIOCGWINSZ, &size) == 0, size.ws_col > 0 else { return (80, 24) }
        return (Int(size.ws_col), Int(size.ws_row))
    }

    private var boxWidth: Int { max(size.columns - 7, 1) }

    /// Draws the window soon, with whatever else changes until then.
    private func update() {
        guard drawing == nil else { return }
        drawing = Task {
            // Nothing cancels it.
            try? await Task.sleep(for: .milliseconds(15))
            drawing = nil
            if isOpen { draw() }
        }
    }

    private func draw() {
        let size = Self.currentSize()
        if size != self.size {
            self.size = size
            rows = lines.flatMap { $0.rows(in: size.columns - 1) }
            (top, selection) = (nil, nil)
        }
        var (bottom, cursor) = bottom()
        // A small window has room only for the end of it.
        hiddenRows = max(bottom.count - size.rows + 1, 0)
        bottom.removeFirst(hiddenRows)
        cursor.row = max(cursor.row - hiddenRows, 0)
        viewHeight = max(size.rows - bottom.count, 1)
        let view = firstRow..<min(firstRow + viewHeight, rows.count)
        let clear = "\u{1B}[K"
        var screen = view.map { marked($0).escaped + clear }
        screen += [String](repeating: clear, count: viewHeight - screen.count)
        if let heading { screen[0] = headingRow(heading).escaped + clear }
        // The bar at the edge tells which part of the conversation is in view.
        if rows.count > viewHeight {
            let height = max(viewHeight * viewHeight / rows.count, 1)
            let start = firstRow * (viewHeight - height) / (rows.count - viewHeight)
            for row in start..<start + height {
                screen[row] += "\u{1B}[\(size.columns)G" + [Cell("▐", .dim)].escaped
            }
        }
        screen += bottom.map { $0.escaped + clear }
        var changes = ""
        for (index, row) in screen.enumerated() {
            if shown.rows.indices.contains(index), shown.rows[index] == row { continue }
            changes += "\u{1B}[\(index + 1);1H\(row)"
        }
        let place = "\u{1B}[\(viewHeight + cursor.row + 1);\(cursor.column + 1)H"
        guard !changes.isEmpty || place != shown.cursor else { return }
        shown = (screen, place)
        Self.send("\u{1B}[?25l\(changes)\(place)\u{1B}[?25h")
    }

    /// What stands below the conversation, and where in it the cursor is.
    private func bottom() -> (rows: [[Cell]], cursor: (row: Int, column: Int)) {
        let width = size.columns - 1
        var rows = [[], [Cell]("  \(status?() ?? "")", .dim)]
        func waitingRow(_ text: String, _ help: String) -> [Cell] {
            let help = help.isEmpty ? [] : [Cell](" · \(help)", .accent)
            let line = [Cell]("  › \(text.prefix { !$0.isNewline })", .dim)
            return line.cut(to: max(width - help.width, 0)) + help
        }
        rows += queue.enumerated().map { index, text in
            waitingRow(text, index < waiting.count ? "ctrl-s or a click sends it now" : "")
        }
        if let stash { rows.append(waitingRow(stash.string, "ctrl-s or a click brings it back")) }
        // A single one stands only in the box.
        let completions = completions
        if completions.count > 1 {
            rows += completions.enumerated().map { index, completion in
                [Cell](index == suggested ? "  › " : "    ", .accent) + [Cell](completion.text, .dim)
            }
        }

        let first = min(max(chosen - Self.listHeight + 1, 0), max(choices.count - Self.listHeight, 0))
        let nameWidth = (choices.map(\.text.count).max() ?? 0) + 2
        for (index, choice) in choices.enumerated().dropFirst(first).prefix(Self.listHeight) {
            let style: Style = index == chosen ? .accent : []
            var text = [Cell](choice.text, style)
            if !choice.help.isEmpty { text = text.padded(to: nameWidth) + [Cell](choice.help, .dim) }
            let lead = [Cell](index == chosen ? "  › " : "    ", style)
            // The other rows of a long answer begin below its text, not below its letter.
            let line = Line(source: .loom, lead: lead, text: text, indent: options.isEmpty ? 4 : 7)
            rows += line.rows(in: width).map(\.cells)
        }

        let label = label
        let room = max(width - label.width - 3, 0)
        let title = title.isEmpty || title.count + 4 > room ? [] : [Cell](" \(title) ") + [Cell]("─", .dim)
        let line = String(repeating: "─", count: max(room - title.width, 0))
        rows.append([Cell]("╭─", .dim) + label + [Cell](line, .dim) + title + [Cell]("╮", .dim))
        let (text, place) = draft.rows(in: boxWidth, completedBy: completion ?? "")
        let height = max(size.rows / 3, 1)
        let above = max(place.row - height + 1, 0)
        let cursor = (row: rows.count + place.row - above, column: 4 + place.column)
        for (index, row) in text.enumerated().dropFirst(above).prefix(height) {
            rows.append(
                [Cell]("│ ", .dim) + [Cell](index == 0 ? "› " : "  ", .accent)
                    + row.padded(to: boxWidth) + [Cell](" │", .dim))
        }
        rows.append([Cell]("╰" + String(repeating: "─", count: max(width - 2, 0)) + "╯", .dim))
        if let hint = hint ?? top.map({ _ in "scrolled up, esc goes back" }) {
            rows.append([Cell](" \(hint)", .accent))
        } else {
            func part(_ text: String, _ style: Style = .dim) -> [Cell] {
                [Cell](" · ", .dim) + [Cell](text, style)
            }
            let fullness = fullness()
            // A narrow window shows only the first ones.
            var footer = [Cell](" \(folderName)", .accent)
            footer += isManual ? part("manual") : part("auto", .accent)
            footer += part("effort \(effort.rawValue)", effort == .high ? .dim : .accent)
            let contextStyle: Style = fullness < Self.nearlyFull ? .dim : .yellow
            footer += part("context \(Int(fullness * 100))% full", contextStyle)
            footer += part(model)
            if !summary.isEmpty { footer += part(summary) }
            let tips = part(Self.tips)
            rows.append(footer.width + tips.width > width ? footer : footer + tips)
        }
        return (rows.map { $0.cut(to: width) }, cursor)
    }

    /// What the box is for right now.
    private var label: [Cell] {
        if asker != nil {
            let keys =
                options.isEmpty
                ? "enter: yes · n: no · or write what to do instead"
                : "↑ ↓ or its letter, then enter · or write another answer"
            return [Cell](" \(keys) ", .yellow)
        }
        let count = completions.count
        if count > 0 { return [Cell](" tab takes it\(count > 1 ? " · ↓ the next one" : "") ", .dim) }
        guard let start else { return [] }
        let time = ContinuousClock.now - start
        let work = "working \(time.formatted(Self.units))"
        let frame = Int(time / .milliseconds(100)) % Self.spinner.count
        let key = top == nil ? "esc" : "ctrl-c"
        return [Cell](" \(Self.spinner[frame]) \(work) · \(key) to stop ", .accent)
    }
}

extension String {
    /// The language of the block of code that begins here in Markdown, empty if it isn't named or if the
    /// block ends here. Nil if neither is so.
    fileprivate var fence: String? {
        wholeMatch(of: #/ *```+ *([^\s`]*).*/#).map { String($0.1) }
    }
}
