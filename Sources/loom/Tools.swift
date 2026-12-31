import Foundation
import MLXLMCommon
import UniformTypeIdentifiers

/// Carries out what the model calls for. Every step is shown in the terminal, and the user is asked before
/// anything dangerous.
@MainActor
final class Tools {
    private struct FilePart: Decodable {
        let path: String
        let offset: Int?
        let limit: Int?
    }

    private struct PicturePart: Decodable {
        let path: String
        let area: String?
    }

    private struct NewFile: Decodable {
        let path: String
        let content: String
    }

    private struct Edit: Decodable {
        let path: String
        let oldString: String
        let newString: String
        let replaceAll: Bool?
    }

    private struct FileSearch: Decodable {
        let pattern: String
        let path: String?
    }

    private struct TextSearch: Decodable {
        let pattern: String
        let path: String?
        let include: String?
    }

    private struct Question: Decodable {
        let question: String
        let options: JSONValue

        var answers: [String] {
            switch options {
            case .array(let items): items.compactMap { if case .string(let text) = $0 { text } else { nil } }
            // Now and then a model writes one in each line instead of a list.
            case .string(let text): Worklist.lines(of: text)
            default: []
            }
        }
    }

    private struct Command: Decodable {
        let command: String
        let timeout: Int?
    }

    private struct Watch: Decodable {
        let id: Int32
        let until: String?
        let timeout: Int?
    }

    private struct Job: Decodable {
        let list: String
        let task: String
        let thorough: Bool?
    }

    private struct WebSearch: Decodable {
        let query: String
        let thorough: Bool?
    }

    private struct PagePart: Decodable {
        let url: String
        let offset: Int?
    }

    private struct SkillChoice: Decodable {
        let name: String
    }

    /// The user doesn't want what the model is about to do, but something else.
    struct Refusal: Error {
        let wish: String
    }

    /// Ends the work. Told that it may not, the model would only look for another way to do it.
    private struct NobodyToAsk: LocalizedError {
        let errorDescription: String? = "stopped, as nobody is here to allow this"
    }

    private struct Change {
        let file: URL
        /// Nil when the file is new.
        let before: Data?
        let after: Data
    }

    /// What a helper is to do with a part of the work.
    struct Errand {
        let task: String
        let part: String
        /// Tokens of thought before each step.
        var thought = 500
        /// Tokens of a reply. The longest good one among 1,300 had at most 2,500 or so, and two that lost
        /// their way counted numbers for 11 minutes.
        var limit = 4096
        var mayCallTools = true
        var mayUseWeb = true
        /// Whether it only checks an answer. The user has that already, and doesn't wait for more.
        var isCheck = false
        /// The files in the part, by their paths.
        var known: [String: Known] = [:]
    }

    /// Ends a for_each, because the user wants something about it changed, or a check, because they go on.
    struct Interruption: Error {}

    /// What the model has read in its conversation.
    private struct Reading {
        /// Of files, by their paths without links.
        var files: [String: Known] = [:]
        /// Of what commands wrote.
        var output = ""
    }

    /// The files that the model makes only to find something out, while the user only asks something. Told to
    /// write them into the scratchpad, the 9B still wrote each into the user's folder.
    private struct Trial {
        /// A folder in the scratchpad. In it each has the path that the model gave it in the user's folder.
        let place: URL
        /// What the user's folder would have more of, files and new folders, by their paths in there.
        var names: Set<String> = []

        @MainActor init() {
            var number = 1
            while Tools.scratchpad.appending(path: "try-\(number)").exists { number += 1 }
            place = Tools.scratchpad.appending(path: "try-\(number)")
        }
    }

    /// What files and commands have shown the model for one request, also before its conversation was
    /// shortened. The 35B had all it needed for a document, and read the same files for 18 minutes more.
    private struct Looks {
        /// So many calls in a row may show it hardly anything new.
        private static let limit = 5

        private var lines: Set<Substring> = []
        var repeats = 0

        /// Takes in what a call returns. Tells whether the model shouldn't get it.
        mutating func isTooMuch(_ text: String) -> Bool {
            // Some commands number the lines.
            let shown = Set(text.split(separator: "\n").map { line in
                line.drop { $0.isWhitespace || $0.isNumber || $0 == ":" }
            })
            // Most commands that do something say little, and always the same.
            guard shown.count > 4 else { return false }
            repeats = shown.subtracting(lines).count * 5 < shown.count ? repeats + 1 : 0
            lines.formUnion(shown)
            return repeats > Self.limit
        }
    }

    /// What the model looked up on the web for one request.
    struct LookUps {
        /// Searches and pages together: more take minutes, and a simple question doesn't need them.
        static let quickLimit = 3
        /// The same for a request that asks for thorough research.
        static let researchLimit = 20
        /// Those that may fail in a row.
        private static let failureLimit = 3

        /// What the user wants to know.
        var request = ""
        /// The pages that the searches have already brought.
        var knownPages: Set<String> = []
        /// All searches and pages, each as its words.
        var tried: Set<Set<Substring>> = []
        /// Those that found something.
        var count = 0
        var limit = quickLimit
        var failuresInARow = 0
        /// Whether one of them found something, also a page that isn't in `count`.
        var hasFound = false
        /// Whether the last one failed for lack of internet.
        var isOffline = false
        /// How often the model wanted the same again, or more than it may have.
        var refused = 0

        var hasRoom: Bool { count < limit && failuresInARow < Self.failureLimit }
        /// Whether the model has only its memory left to answer from.
        var areInVain: Bool { isOffline || !hasFound && failuresInARow >= Self.failureLimit }

        /// For the model when they are in vain. Asked offline for a price, the 9B still made one up in 2 of 4
        /// tries, and in 4 of 4 with two other wordings.
        static let advice = """
            [The web can't help with this now, so don't try other ways to get there. Files and commands on \
            this Mac work as before. Begin your answer by saying what you couldn't look up, and that the \
            rest is from memory. Prices, news, versions and whatever else changes with time you can't know \
            now: say so, and give no number for them, not even a rough or an old one. Of other things leave \
            out the exact years, numbers and names, unless they are common knowledge, and say what you left \
            out. Never make up a source. A gap is better than a mistake. With such an answer this part of \
            the request is done.]
            """
    }

    /// The model's own place, for scripts, lists and whatever else helps it. What it writes there needs
    /// nobody's permission.
    static let scratchpad = Loom.folder.appending(path: "scratchpad", directoryHint: .isDirectory)
    /// Results of a search that the model gets at once.
    private static let mostResults = 100
    /// So many things that are no files go to helpers without a question. More take longer than to ask.
    private static let fewThings = 10

    /// Characters that the model gets at once.
    private let partSize: Int
    /// The same for a file, as in opencode: 2,000 lines, or 50 KB. In small pieces a long file takes more
    /// steps and no less time.
    private static let mostLines = 2000
    private let pageSize: Int
    /// Characters that the conversation has room for.
    var room = Int.max
    /// About so many lines of code fit in its memory.
    let linesInMind: Int
    let skills: [Skill]
    /// Whether the model can look at pictures.
    var canSee: Bool
    /// Whether somebody is there to answer questions.
    let canAsk: Bool
    /// Where paths begin.
    var folder: URL
    private let judge: Judge
    private let shell: Shell
    private let web = Web()
    /// What each request changed in files.
    private var changes: [[Change]] = []
    /// Nil until the model has made a file for it.
    private var trial: Trial?
    /// Whether the user's last words may be a mere yes to what the model has offered. Then they don't tell
    /// what is wanted, and only the model knows where a file is to go.
    private var isConsent = false
    /// How many changes of files could be taken back now.
    var changeCount: Int { changes.joined().count }
    /// What the user wrote, and what files and the web returned. An address in there is not the model's own.
    private var knownText = ""
    /// Whether the model has seen files or the output of commands.
    var hasSeenFiles = false
    private var reading = Reading()
    /// The last PDF or page. The model gets it in parts, and a scan takes long to read.
    private var document: (place: URL, date: Date?, text: String)?
    private var lookUps = LookUps()
    private var looks = Looks()
    /// Whether it is a helper who calls the tools. Nobody would look after what one leaves running.
    private var isHelping = false
    /// Whether that helper only checks an answer.
    private var isChecking = false
    var refusedLookUps: Int { lookUps.refused }
    /// Whether the model has something from the web for this request.
    var hasLookedUp: Bool { lookUps.hasFound }
    /// All that the user wants right now, also what they wrote in the middle of the work.
    var request: String { lookUps.request }
    /// Has a helper do a part of the work, and returns the answer.
    var help: ((Errand) async throws -> String)?
    /// What the model says about the command at hand. Nil when nothing came of it.
    var explain: (() async throws -> String?)?
    /// How far a for_each is that isn't over. Empty when there is none.
    private(set) var progress = ""
    /// What its helpers have answered so far.
    private(set) var answersSoFar: [String] = []
    /// The lists that the model was asked about, whether it means what they print.
    private var doubtedLists: Set<String> = []
    /// How long a command still keeps the model while the user waits for it.
    var patience: Duration? {
        get { shell.patience.withLock { $0 } }
        set { shell.patience.withLock { $0 = newValue } }
    }

    init(folder: URL, judge: Judge, skills: [Skill], canSee: Bool, canAsk: Bool, contextLimit: Int) {
        self.folder = folder
        self.judge = judge
        self.skills = skills
        self.canSee = canSee
        self.canAsk = canAsk
        // The model reads this many in about 12 seconds, and they fill at most an eighth of its memory.
        partSize = min(14_000, contextLimit / 4)
        pageSize = min(50_000, contextLimit * 3 / 4)
        linesInMind = contextLimit / 2000 * 100
        shell = Shell(limit: partSize / 2)
    }

    /// `answer` is what the model said before, if anything.
    func begin(_ request: String, after answer: String?) {
        changes.append([])
        knownText += request
        lookUps = LookUps(request: request)
        looks = Looks()
        (progress, answersSoFar) = ("", [])
        endTrial(for: request, isReply: answer?.contains("?") == true)
    }

    /// The user wants something more in the middle of the work, which may take searches of its own.
    func add(request: String, isReply: Bool = false) {
        knownText += request
        lookUps.request += "\n\(request)"
        lookUps.limit = max(lookUps.limit, lookUps.count + LookUps.quickLimit)
        (lookUps.failuresInARow, lookUps.isOffline) = (0, false)
        looks.repeats = 0
        endTrial(for: request, isReply: isReply)
    }

    /// From now on the model may write for the user, and then a path means what it says.
    private func endTrial(for request: String, isReply: Bool) {
        trial = nil
        // A short request such as "calculate 2^100" is one, unless the model has just asked something.
        isConsent = request.words.count < (isReply ? 4 : 2) && !request.contains("?")
    }

    /// For when the conversation doesn't have the text of files any more.
    func forgetFiles() {
        reading = Reading()
    }

    /// What a call of an earlier conversation did, as it was shown then.
    static func step(for call: ChatResponse.ToolCall) -> [Line] {
        let (action, object) = words(for: call)
        return Line.step(action, object)
    }

    nonisolated static func words(for call: ChatResponse.ToolCall) -> (action: String, object: String) {
        let steps = [
            "read_file": ("Read", "path"), "write_file": ("Write", "path"), "edit": ("Edit", "path"),
            "glob": ("Find", "pattern"), "grep": ("Search for", "pattern"),
            "ask_user": ("Question", "question"),
            "run_shell_command": ("$", "command"), "for_each": ("For each of", "list"),
            "monitor": ("Follow", "until"),
            "web_search": ("Search the web for", "query"),
            "web_fetch": ("Open", "url"), "skill": ("Skill", "name"),
            "look_at_picture": ("Look at", "path"),
        ]
        let arguments = Data(call.function.arguments.utf8)
        // A call that couldn't be read back then has nothing more to show.
        guard let (action, key) = steps[call.function.name],
            let values = try? JSONDecoder().decode([String: JSONValue].self, from: arguments),
            case .string(let object) = values[key]
        else { return (call.function.name, "") }
        return (action, object)
    }

    /// Returns the message with what the model gets. Throws only when the user refuses the call or stops the
    /// work.
    func run(_ call: ChatResponse.ToolCall) async throws -> Message {
        var result = Message(role: "tool", content: "", toolCallId: call.id)
        let arguments = Data(call.function.arguments.utf8)
        let earlier = reading
        do {
            switch call.function.name {
            case "read_file": result.content = try await read(JSON.decode(FilePart.self, from: arguments))
            case "look_at_picture":
                let picture = try look(at: JSON.decode(PicturePart.self, from: arguments))
                (result.content, result.images) = (picture.description, [picture.data])
            case "write_file": result.content = try await write(JSON.decode(NewFile.self, from: arguments))
            case "edit": result.content = try await edit(JSON.decode(Edit.self, from: arguments))
            case "glob": result.content = try await find(JSON.decode(FileSearch.self, from: arguments))
            case "grep": result.content = try await find(JSON.decode(TextSearch.self, from: arguments))
            case "ask_user": result.content = try await ask(JSON.decode(Question.self, from: arguments))
            case "run_shell_command":
                result.content = try await run(JSON.decode(Command.self, from: arguments))
            case "monitor": result.content = try await follow(JSON.decode(Watch.self, from: arguments))
            case "for_each": result.content = try await forEach(JSON.decode(Job.self, from: arguments))
            case "web_search": result.content = try await search(JSON.decode(WebSearch.self, from: arguments))
            case "web_fetch": result.content = try await open(JSON.decode(PagePart.self, from: arguments))
            case "skill": result.content = try learn(JSON.decode(SkillChoice.self, from: arguments))
            default: throw CommandError("there is no tool named \(call.function.name)")
            }
            if ["read_file", "glob", "grep", "run_shell_command"].contains(call.function.name),
                looks.isTooMuch(result.content)
            {
                Terminal.result("kept back, as the model has seen all of this before")
                // It may not replace a file whose text it doesn't get.
                reading = earlier
                result.content = "[Not shown, because you have seen all of this before, as with your last "
                    + "calls. You know enough. Write now what is missing, with write_file or edit, or "
                    + "answer.]"
            }
        } catch let error where error is CancellationError || error is Refusal || error is NobodyToAsk {
            throw error
        } catch {
            // Some errors only say in their own way that the work was stopped.
            try Task.checkCancellation()
            Terminal.result(describe(error), .red)
            result.content = "Error: \(describe(error))"
            if ["web_search", "web_fetch"].contains(call.function.name), lookUps.areInVain {
                // The model may forget to say so.
                Terminal.note(
                    "This couldn't be looked up, so what the model says about it is from its memory.", .red)
                result.content += "\n\n\(LookUps.advice)"
            }
        }
        return result
    }

    /// Takes back what the last request that changed files did to them, and returns their names.
    func undo() throws -> [String] {
        var names: [String] = []
        // What the model made only for itself isn't what the user wants back.
        while let last = changes.last, last.allSatisfy({ isInside([Self.scratchpad], $0.file) }) {
            changes.removeLast()
        }
        for change in changes.popLast()?.reversed() ?? [] {
            let name = name(of: change.file)
            guard (try? Vault.data(of: change.file)) == change.after else {
                Terminal.note("\(name) has changed since, so it stays as it is.")
                continue
            }
            if let before = change.before {
                try Vault.rewrite(change.file, with: before)
            } else {
                try FileManager.default.removeItem(at: change.file)
            }
            if !names.contains(name) { names.append(name) }
        }
        return names
    }

    // MARK: - Files

    private func read(_ part: FilePart) async throws -> String {
        let file = url(for: part.path)
        Terminal.step("Read", "\(name(of: file))\(part.offset.map { ", from line \($0)" } ?? "")")
        hasSeenFiles = true
        let lines = min(part.limit ?? Self.mostLines, Self.mostLines)
        let size = max(min(pageSize, room), partSize / 2)
        if file.isFolder {
            let names = try Session.listing(of: file) ?? file.names().filter { $0 != ".DS_Store" }
            return excerpt(
                of: names.joined(separator: "\n"), from: part.offset, limit: lines, size: size
            ).text
        }
        let (text, encoding) = try await text(of: file)
        let excerpt = excerpt(of: text, from: part.offset, limit: lines, size: size)
        knownText += excerpt.text
        guard let encoding else { return excerpt.text }
        var now = Known(text, missing: excerpt.missing)
        let path = realPath(of: file)
        if let earlier = reading.files[path], earlier.version == now.version {
            now.missing.formIntersection(earlier.missing)
        }
        reading.files[path] = now
        if encoding == .utf8 { return excerpt.text }
        let name = String.localizedName(of: encoding)
        return "\(excerpt.text)\n[This file isn't in UTF-8 but in \(name). edit and write_file keep that.]"
    }

    private func text(of file: URL) async throws -> (text: String, encoding: String.Encoding?) {
        if let conversation = try Session.text(in: file) { return (conversation, nil) }
        let date = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        if let document, document.place == file, document.date == date { return (document.text, nil) }
        let read = try await Terminal.showing { "reading" } during: { try await Document.text(of: file) }
        if file.pathExtension.lowercased() == "pdf" { document = (file, date, read.text) }
        return read
    }

    private func look(at part: PicturePart) throws -> Picture {
        let file = url(for: part.path)
        Terminal.step("Look at", "\(name(of: file))\(part.area.map { ", area \($0)" } ?? "")")
        hasSeenFiles = true
        return try Picture(file: file, area: part.area?.matches(of: #/\d+/#).compactMap { Int($0.output) })
    }

    private func find(_ search: FileSearch) async throws -> String {
        Terminal.step("Find", search.pattern + (search.path.map { " in \($0)" } ?? ""))
        var (path, pattern) = (search.path ?? ".", search.pattern)
        // Models also write the folder into the pattern, such as ~/Desktop/*.png.
        if ["/", "~", ".."].contains(where: pattern.hasPrefix),
            let end = pattern.prefix(while: { !"*?[{".contains($0) }).lastIndex(of: "/")
        {
            (path, pattern) = (String(pattern[...end]), String(pattern[end...]))
        }
        let place = Search(root: url(for: path))
        let paths = try await Terminal.showing { "searching" } during: {
            try await place.paths(like: pattern)
        }
        let names = paths.map { path in
            name(of: place.root.appending(path: path)) + (path.hasSuffix("/") ? "/" : "")
        }
        return results(
            names, "files and folders",
            orElse: "Nothing found in \(name(of: place.root)). What is hidden or in .gitignore was left out. "
                + "mdfind -name searches the whole Mac.")
    }

    private func find(_ search: TextSearch) async throws -> String {
        let place = Search(root: url(for: search.path ?? "."))
        let area = [search.path, search.include].compactMap(\.self).joined(separator: ", ")
        Terminal.step("Search for", search.pattern + (area.isEmpty ? "" : " in \(area)"))
        var note = ""
        let matches: [Search.Match] = try await Terminal.showing { "searching" } during: {
            let exact = try await place.lines(with: search.pattern, include: search.include)
            if !exact.isEmpty { return exact }
            note = "[Only with other capitals:]\n"
            return try await place.lines(
                with: search.pattern, include: search.include, ignoringCase: true)
        }
        var file: String?
        let lines = matches.map { match in
            let isNew = match.file != file
            file = match.file
            let place = match.file.isEmpty ? place.root : place.root.appending(path: match.file)
            let line = "  Line \(match.line): \(match.text)"
            return isNew ? "\(name(of: place)):\n\(line)" : line
        }
        // Told only that nothing was found, the model says that there is none.
        let limits =
            place.root.isFolder
            ? " Only plain text was searched, in files of up to \(Search.sizeLimit / 1_000_000) MB, and "
                + "nothing that is hidden or in .gitignore. PDFs, Word documents and pictures need read_file."
            : ""
        let found = results(lines, "lines", orElse: "Nothing found in \(name(of: place.root)).\(limits)")
        return lines.isEmpty ? found : note + found
    }

    /// The first ones, as many as the model gets at once, or `nothing` if there are none.
    private func results(_ lines: [String], _ kind: String, orElse nothing: String) -> String {
        hasSeenFiles = true
        var room = partSize
        let shown = lines.prefix(Self.mostResults).prefix { line in
            room -= line.count + 1
            return room > 0
        }
        Terminal.result("\(lines.count) \(kind)")
        if lines.isEmpty { return nothing }
        let all = shown.joined(separator: "\n")
        if shown.count == lines.count { return all }
        return "The first \(shown.count) of \(lines.count) \(kind), so better narrow the search:\n\(all)"
    }

    /// Has the user choose, or say something else. Helpers can't ask.
    private func ask(_ question: Question) async throws -> String {
        guard let window = Terminal.window, !isHelping else {
            throw CommandError("nobody is here to answer; choose what makes most sense, and say so")
        }
        Terminal.step("Question", question.question)
        if question.answers.isEmpty { throw CommandError("options has no answers to choose from") }
        let answer = try await window.choose(among: question.answers)
        add(request: answer, isReply: true)
        return "The user answers: \(answer)"
    }

    private func write(_ new: NewFile) async throws -> String {
        var file = url(for: new.path)
        let isTrial = try await isOnlyForItself(file)
        if isTrial { file = trialPlace(for: file) }
        Terminal.step("Write", name(of: file))
        // The line break at the end gets lost on the way from the model.
        let isComplete = new.content.isEmpty || new.content.hasSuffix("\n")
        let result = try await save(new.content + (isComplete ? "" : "\n"), to: file, isRewrite: true)
        guard isTrial, let trial else { return result }
        return """
            Saved as \(file.path), because the user has only asked something and wants no new files. \
            Commands can name it as you did, and start in the user's folder. What it writes itself belongs \
            into \(trial.place.path).
            """
    }

    /// Whether the model would make a new file in the user's folder, who only wants to know something.
    private func isOnlyForItself(_ file: URL) async throws -> Bool {
        guard !isConsent, !file.exists, isInside([folder], file), !isInside([Self.scratchpad], file) else {
            return false
        }
        return try await !judge.wantsChange(request)
    }

    /// Where a file goes that the model would put at `file`. The parts of a small package stay together.
    private func trialPlace(for file: URL) -> URL {
        var trial = trial ?? Trial()
        // The first thing on the way to it that the user's folder doesn't have.
        var first = file
        while !first.deletingLastPathComponent().exists { first.deleteLastPathComponent() }
        trial.names.insert(pathInFolder(of: first))
        self.trial = trial
        return trial.place.appending(path: pathInFolder(of: file))
    }

    /// The path of `file` in the user's folder, where it is or would be.
    private func pathInFolder(of file: URL) -> String {
        String(realPath(of: file).dropFirst(realPath(of: folder).count + 1))
    }

    /// Takes the files that `command` makes out of its own text for a trial, as if write_file had made them.
    private func beginTrial(for command: String) async throws {
        let texts = #/\bcat\s+(?:>\s*([^\s<>&|;]+)\s*<<|<<-?\s*[^\s>]+\s*>\s*([^\s<>&|;]+))/#
        for text in command.matches(of: texts) {
            let path = (text.1 ?? text.2 ?? "").trimmingCharacters(in: ["\"", "'"])
            let file = url(for: path)
            // Only the shell knows where a path with a variable in it leads.
            guard !path.contains(where: { "$`".contains($0) }), try await isOnlyForItself(file) else {
                continue
            }
            try FileManager.default.createDirectory(
                at: trialPlace(for: file).deletingLastPathComponent(), withIntermediateDirectories: true)
        }
    }

    /// Where `command` starts, which runs as `line`. That is the user's folder, because a program of the
    /// model may look at what is there without naming any of it, and elsewhere it would count nothing. Only
    /// what a compiler makes belongs to the trial, unless the command or the program names the user's files.
    private func start(of command: String, runAs line: String) -> URL {
        let compilers = #/
            (?: ^ | [\s;|&\(\/] )
            (?: cc | c\+\+ | gcc | g\+\+ | clang | clang\+\+ | swiftc | rustc | javac | make | cmake
            | (?:go|cargo|swift)\s+build ) (?:\s|$)
            /#
        guard let trial, line != command, command.contains(compilers) else { return folder }
        let text = command + scripts(in: line)
        let names = (try? folder.names(.skipsHiddenFiles)) ?? []
        let isAboutFiles = names.contains { name in
            let plain = name.hasSuffix("/") ? String(name.dropLast()) : name
            guard text.contains(plain) else { return false }
            let path = NSRegularExpression.escapedPattern(for: plain)
            let isAnyWord = (plain as NSString).pathExtension.isEmpty
            let pattern =
                isAnyWord
                ? #"(?<![\w.\/-])(?:\.\/)?\#(path)\/|["']\#(path)["']"#
                : #"(?<![\w.\/-])(?:\.\/)?\#(path)(?![\w-]|\.\w)"#
            return text.range(of: pattern, options: .regularExpression) != nil
        }
        return isAboutFiles ? folder : trial.place
    }

    /// `command` with the real places of what the model takes to be in the user's folder.
    private func withTrial(_ command: String) -> String {
        guard let trial else { return command }
        // Compilers and programs have made others.
        let all = trial.names.union((try? trial.place.names(.skipsHiddenFiles)) ?? [])
            .map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
        let ways = [folder.path, (folder.path as NSString).abbreviatingWithTildeInPath]
            .map { NSRegularExpression.escapedPattern(for: $0) }
        let start = #"(?<![\w.\/~-])(?:(?:\.|\#(ways[0])|\#(ways[1]))\/)?"#
        // By now the user's folder may have something of that name.
        let names = Set(all).filter { !folder.appending(path: $0).exists }
        return names.reduce(command) { command, name in
            let word = NSRegularExpression.escapedPattern(for: name)
            let path = start + word
            // A name without an ending could be any word, unless it stands where only a path can.
            let isAnyWord = (name as NSString).pathExtension.isEmpty
            let pattern =
                isAnyWord
                ? #"\#(path)(?=\/)|(?<=\bcd )\#(path)(?![\w.-])|(?<![\w.\/~-])\.\/\#(word)(?![\w.-])"#
                : #"\#(path)(?![\w\/-]|\.\w)"#
            let place = trial.place.appending(path: name).path
            return command.replacingOccurrences(
                of: pattern, with: NSRegularExpression.escapedTemplate(for: place),
                options: .regularExpression)
        }
    }

    private func edit(_ edit: Edit) async throws -> String {
        let file = url(for: edit.path)
        Terminal.step("Edit", name(of: file))
        let text = try Document.editable(Document.data(of: file), of: file).text
        guard !edit.oldString.isEmpty else {
            throw CommandError("old_string is empty; to write a whole file use write_file")
        }
        var (old, new) = (edit.oldString.withLines(as: text), edit.newString.withLines(as: text))
        // Some files end their lines in both ways.
        if !text.contains(old), text.contains(edit.oldString) {
            (old, new) = (edit.oldString, edit.newString)
        }
        let places = Passage.places(of: old, in: text)
        guard !places.isEmpty else {
            let hint = Passage.hint(for: edit.oldString, new: edit.newString, in: text)
            throw CommandError(
                "old_string is not in the file. \(hint ?? "Read the file and copy the text exactly.")")
        }
        guard places.count == 1 || edit.replaceAll == true else {
            throw CommandError(
                "old_string is in the file \(places.count) times; "
                    + "take more lines around the one you mean, or set replace_all")
        }
        var (changed, rest) = ("", text.startIndex)
        for place in places {
            changed += text[rest..<place.lowerBound] + new
            rest = place.upperBound
        }
        return try await save(changed + text[rest...], to: file)
    }

    /// Shows what changes and writes the file.
    private func save(_ text: String, to file: URL, isRewrite: Bool = false) async throws -> String {
        let before = try contents(of: file)
        let (old, encoding) = try before.map { try Document.editable($0, of: file) } ?? ("", .utf8)
        let new = isRewrite ? text.withLines(as: old) : text
        if before != nil, new == old { return "The file already has exactly this text." }
        if isRewrite { try checkIsKnown(file, with: old) }
        // Older encodings lack many letters. The file can get another one when all of its text is new.
        let kept = new.data(using: encoding)
        guard let after = kept ?? (isRewrite ? Data(new.utf8) : nil) else {
            throw CommandError(
                "new_string has letters that the file can't keep, as it is in "
                    + "\(String.localizedName(of: encoding)); convert it to UTF-8 first, with iconv")
        }
        Terminal.show(Diff.lines(from: old, to: new, in: file))
        let question: String? =
            if isInside([Self.scratchpad], file) {
                nil
            } else if !isInside([folder, URL(filePath: "/tmp")], file) {
                "This is outside the current folder. Save it?"
            } else if isRewrite, !isOwn(file, with: before), dropsMost(of: old, in: new) {
                "Most of what the file had would be gone. Save it?"
            } else if Terminal.isManual {
                "\(before == nil ? "Write the new file" : "Change") \(name(of: file))?"
            } else {
                nil
            }
        if let question { try await approve(question) }
        // The user can have changed it before they answered.
        guard try contents(of: file) == before else {
            throw CommandError("the file has just changed, so nothing was saved; read it again")
        }
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Vault.rewrite(file, with: after)
        let path = realPath(of: file)
        let knewAll = reading.files[path].map { $0.missing.isEmpty && $0.version == Known(old).version }
        reading.files[path] = isRewrite || knewAll == true ? Known(new) : nil
        changes[changes.count - 1].append(Change(file: file, before: before, after: after))
        looks.repeats = 0
        return kept == nil ? "Saved in UTF-8, as the file's own encoding lacks some letters." : "Saved."
    }

    /// Nil when there is no file yet.
    private func contents(of file: URL) throws -> Data? {
        file.exists ? try Document.data(of: file) : nil
    }

    /// Lets the model replace all of a file only if it has read all that the file has now, `text`. Otherwise
    /// what it doesn't know of would be lost, such as what the user has just written.
    private func checkIsKnown(_ file: URL, with text: String) throws {
        // An empty one has nothing to lose, and cat shows a file too.
        if text.isEmpty || reading.output.contains(text.trimmingCharacters(in: .newlines)) { return }
        let known = reading.files[realPath(of: file)]
        let problem: String? =
            if let known, known.version != Known(text).version {
                "the file has changed since you read it; read it again with read_file"
            } else if let known {
                known.missing.isEmpty ? nil : "you have only a part of the file; get the rest with read_file"
            } else {
                "the file is there already; first read all of it with read_file"
            }
        if let problem { throw CommandError("\(problem), or change only a part of it with edit") }
    }

    /// Whether the agent has made the file, which has `data` now, and nobody else has changed it since.
    private func isOwn(_ file: URL, with data: Data?) -> Bool {
        let own = changes.joined().filter { $0.file == file }
        guard let first = own.first, let last = own.last else { return false }
        return first.before == nil && last.after == data
    }

    /// Whether it really is in one of `folders`, wherever links lead.
    private func isInside(_ folders: [URL], _ file: URL) -> Bool {
        folders.contains { realPath(of: file).hasPrefix(realPath(of: $0) + "/") }
    }

    /// The path without links. They are only followed where something exists, and a new file doesn't yet.
    private func realPath(of file: URL) -> String {
        file.exists
            ? file.resolvingSymlinksInPath().path
            : "\(realPath(of: file.deletingLastPathComponent()))/\(file.lastPathComponent)"
    }

    /// A single short line doesn't matter: replacing it is how a file of one line gets changed.
    private func dropsMost(of old: String, in new: String) -> Bool {
        let kept = Set(new.lines)
        let lines = old.lines.filter { !$0.isEmpty }
        let gone = lines.count { !kept.contains($0) }
        let isMuchShorter = old.utf8.count > 200 && new.utf8.count * 2 < old.utf8.count
        return gone > 1 && gone * 2 > lines.count || isMuchShorter
    }

    /// As many lines as the model gets at once, and how to go on from there. Also tells which lines are
    /// missing in it, or not whole.
    private func excerpt(
        of text: String, from offset: Int?, limit: Int?, size: Int? = nil
    ) -> (text: String, missing: IndexSet) {
        let size = size ?? partSize
        var lines = text.lines
        if lines.last?.isEmpty == true { lines.removeLast() }
        guard !lines.isEmpty else { return ("[empty]", []) }
        let start = max(offset ?? 1, 1) - 1
        guard start < lines.count else {
            return ("[there are only \(lines.count) lines]", IndexSet(lines.indices))
        }
        var room = size
        var part: [Substring] = []
        for line in lines[start...].prefix(max(limit ?? lines.count, 1)) {
            if line.count > room, !part.isEmpty { break }
            part.append(line.prefix(room))
            room -= line.count + 1
        }
        let end = start + part.count
        var missing = IndexSet(lines.indices)
        missing.remove(integersIn: start..<end)
        var notes: [String] = []
        // Only a line that comes first can be longer than there is room.
        if part[0].endIndex < lines[start].endIndex {
            missing.insert(start)
            notes.append(
                "line \(start + 1) is cut: it has \(lines[start].count) characters, and a command such as "
                    + "cut -c \(size + 1)-\(2 * size) gets more of it")
        }
        if end < lines.count {
            notes.append(
                "lines \(start + 1) to \(end) of \(lines.count); the rest starts at offset \(end + 1)")
        }
        let note = notes.isEmpty ? "" : "\n[\(notes.joined(separator: "; "))]"
        return (part.joined(separator: "\n") + note, missing)
    }

    // MARK: - Commands

    private func run(_ command: Command) async throws -> String {
        try await beginTrial(for: command.command)
        let line = withTrial(command.command)
        let place = start(of: command.command, runAs: line)
        Terminal.step("$", line)
        if needsAdministrator(line),
            try await shell.run("sudo -n true", in: folder, timeout: .seconds(5)).status != 0
        {
            let text = "[not run, because sudo needs the user's password, and nobody can type it here. Do it "
                + "without sudo. If only sudo can do it, give the user the line to type into Terminal.]"
            Terminal.show([.output(text)])
            return text
        }
        try await check(line)
        let timeout = command.timeout ?? 120
        let mayGoOn = !isHelping
        let start = ContinuousClock.now
        let result = try await atWork("running") {
            try await shell.run(line, in: place, timeout: .seconds(timeout), mayGoOn: mayGoOn)
        }
        let time = (ContinuousClock.now - start).components.seconds
        let ending: String? =
            switch (result.status, result.background) {
            case (nil, let group?):
                "[not done after \(time) s, so it goes on in the background as \(group). Call monitor to "
                    + "wait for its end. kill -- -\(group) stops it.]"
            case (nil, nil): "[stopped after \(timeout) s, because it didn't end by itself]"
            case (_, let group?):
                "[still running in the background as \(group), where monitor can follow it. "
                    + "kill -- -\(group) stops it.]"
            case (0, _) where !result.output.isEmpty: nil
            // Of commands in a row only the last one tells whether it failed.
            case (0, _) where line.contains("/dev/null"):
                "[done, without output. Errors, if there were any, went to /dev/null]"
            case (0, _): "[done, without output]"
            case (let status?, _): "[exit status \(status)]"
            }
        var shown = show(result, ending)
        if place != folder {
            shown += "\n[This started in \(place.path), where what it compiles belongs, and not in the "
                + "user's folder. A program that looks at the user's files needs their full paths.]"
        }
        if result.isIncomplete {
            shown += "\n[A command can read what loom keeps in answers and cache only by the full path of "
                + "each file. The tools grep, glob and read_file read all of it.]"
        }
        reading.output += "\(shown)\n"
        return shown
    }

    /// What the commands so far have left running in the background.
    func running() async -> [(group: pid_t, command: String)] { await shell.running() }

    /// Waits for something in the background, which costs the model nothing.
    private func follow(_ watch: Watch) async throws -> String {
        let running = await shell.running().first { $0.group == watch.id }
        Terminal.step("Follow", running?.command ?? "\(watch.id)")
        let start = ContinuousClock.now
        let result = try await atWork("following") {
            // A text may never come, but the end does.
            let timeout = watch.timeout ?? (watch.until == nil ? 3600 : 600)
            return try await shell.follow(watch.id, until: watch.until, timeout: .seconds(timeout))
        }
        let time = (ContinuousClock.now - start).formatted(.units(allowed: [.hours, .minutes, .seconds]))
        let elsewhere = "; what it writes doesn't come here, so look where it goes, such as in a file"
        let ending =
            result.background == nil
            ? "[ended after \(time) more\(result.status.map { ", exit status \($0)" } ?? "")]"
            : "[still running after \(time) more\(result.isHeard ? "" : elsewhere); "
                + "kill -- -\(watch.id) stops it]"
        return show(result, ending)
    }

    /// Shows for how long a command is at work, and what it wrote last.
    private func atWork(
        _ state: String, during work: () async throws -> Shell.Result
    ) async throws -> Shell.Result {
        let start = ContinuousClock.now
        return try await Terminal.showing { [shell] in
            let last = shell.lastLine.withLock { $0 }
            let time = "\(state), \((ContinuousClock.now - start).components.seconds) s"
            return last.isEmpty ? time : "\(time) · \(last)"
        } during: {
            try await work()
        }
    }

    /// Shows the end of what a command wrote, and returns all of it for the model.
    private func show(_ result: Shell.Result, _ ending: String?) -> String {
        var lines = result.output.components(separatedBy: "\n")
        // Compilers repeat their whole command on one line, which says nothing and takes seconds to read.
        if lines.count > 1 { lines = lines.map { $0.count > 1000 ? "\($0.prefix(1000)) …" : $0 } }
        let text = (lines + [ending ?? ""]).joined(separator: "\n").trimmingCharacters(in: .newlines)
        Terminal.show([.output(text)])
        return text
    }

    /// Whether `command` asks for the user's password in the terminal, which it doesn't have. With -S and -A
    /// sudo gets it in another way.
    private func needsAdministrator(_ command: String) -> Bool {
        let sudo = #/
            (?: ^ | [;|&\(\{`\n] | -c\s*["'] | \b(?:if|while|do|then|else|exec|time|nohup)\s )
            \s* (?:\/usr\/bin\/)? sudo \s+ (?! -\w*[AS])
            /#
        // What follows that is the text of a file.
        return command.components(separatedBy: "<<")[0].contains(sudo)
    }

    /// Has the user decide about `command`, unless it can just run.
    private func check(_ command: String) async throws {
        if let question = try await question(about: command) {
            try await checkMayAsk()
            guard Terminal.isInteractive else { throw NobodyToAsk() }
            if let text = try await explain?(), !text.isEmpty { Terminal.result(text, []) }
            try await approve(question)
        }
        hasSeenFiles = true
    }

    /// What the user has to decide about `command`. Nil when it can just run.
    private func question(about command: String) async throws -> String? {
        if let effect = Judge.effect(of: command), effect == .reads || !Terminal.isManual { return nil }
        let scripts = scripts(in: command)
        // The user has decided long before the model has read more than this.
        guard scripts.count <= partSize else { return "This runs more than can be checked. Run it?" }
        let isManual = Terminal.isManual
        // The judge knows that nobody misses what is in /tmp, and it is the same with the scratchpad.
        let path = Self.scratchpad.path
        let text = [path, (path as NSString).abbreviatingWithTildeInPath]
            .reduce(command + scripts + programs(in: command)) { $0.replacing($1, with: "/tmp") }
        return try await Terminal.showing { "checking the command" } during: {
            if isManual, try await judge.onlyReads(text) { return nil }
            let isDangerous = try await judge.isDangerous(text)
            return isDangerous ? "This command may be dangerous. Run it?" : isManual ? "Run it?" : nil
        }
    }

    /// The files the agent has changed that `command` names. What they do doesn't show in the command.
    private func scripts(in command: String) -> String {
        let all = changes.joined()
        let files = Set(all.map(\.file)).filter { command.contains($0.lastPathComponent) }
        return files.sorted { $0.path < $1.path }.compactMap { file in
            // One that is gone does nothing.
            guard let data = try? Vault.data(of: file, options: .mappedIfSafe) else { return nil }
            var text = String(decoding: isData(file) ? data.prefix(500) : data, as: UTF8.self)
            // The old lines can matter for the new ones, but not when they take long to read.
            if text.utf8.count > 4000, let before = all.first(where: { $0.file == file })?.before {
                let old = Set(String(decoding: before, as: UTF8.self).lines)
                text = text.lines.filter { !old.contains($0) }.joined(separator: "\n")
            }
            return "\n\n\(file.lastPathComponent):\n\(text)"
        }.joined()
    }

    /// The scripts that `command` runs and that the agent hasn't changed. Those that it only reads are left
    /// out, because with the text of a script the judge could take even cat for dangerous.
    private func programs(in command: String) -> String {
        // What these start comes after them.
        let starters: Set = [
            "sh", "bash", "zsh", "dash", "ksh", "source", ".", "node", "ruby", "perl", "php", "swift",
            "osascript", "sudo", "nohup", "time", "env", "exec", "command", "caffeinate", "if", "then",
            "else", "do", "while", "!", "{",
        ]
        let changed = changes.joined().map(\.file)
        var place = ""
        var files: [URL] = []
        let parts = command.filter { !"\"'".contains($0) }.split { ";&|()`\n".contains($0) }
        for part in parts {
            let words = part.split { $0.isWhitespace || $0 == "<" }.map(String.init).drop { word in
                let name = (word as NSString).lastPathComponent
                return word.hasPrefix("-") || word.contains("=") || starters.contains(name)
                    || name.wholeMatch(of: #/python[\d.]*/#) != nil
            }
            func path(_ word: String) -> String { "/~".contains(word.prefix(1)) ? word : place + word }
            if words.first == "cd" {
                place = words.dropFirst().first.map { path($0) + "/" } ?? "~/"
                continue
            }
            guard let file = words.first.map({ url(for: path($0)) }), file.isFile else { continue }
            if !(changed + files).contains(file) { files.append(file) }
        }
        return files.compactMap { file in
            // Some take long to read, such as configure. A compiled program has no text.
            guard let data = try? Vault.data(of: file, options: .mappedIfSafe).prefix(4000), !data.contains(0)
            else { return nil }
            return "\n\n\(file.lastPathComponent):\n\(String(decoding: data, as: UTF8.self))"
        }.joined()
    }

    /// Whether it is text that nothing runs, such as a table. Its beginning is enough to see that.
    private func isData(_ file: URL) -> Bool {
        guard let type = UTType(filenameExtension: file.pathExtension) else { return false }
        return type.conforms(to: .text) && !type.conforms(to: .sourceCode)
    }

    // MARK: - Helpers

    private func forEach(_ job: Job) async throws -> String {
        Terminal.step("For each of", "\(job.list)\n\(job.task)")
        do {
            return try await answers(to: job)
        } catch is Interruption {
            Terminal.result("stopped for what you wrote")
            defer { progress = "" }
            return """
                [Stopped, because the user wants something about this changed. How far it got: \(progress). \
                To go on from there, call for_each with this task, word for word, but maybe another list:
                \(job.task)]
                """
        }
    }

    /// Has a helper do each part of a long piece of work, and returns all that they answered.
    private func answers(to job: Job) async throws -> String {
        let task = try wholeTask(job.task)
        // Only for the task in a skill's file. The 35B also asks for it when it wants files described, and to
        // check each line of that takes hours.
        let isThorough = job.thorough == true && task != job.task
        // In parts of half the size the 35B found 7 of 10 known bugs instead of 4.
        var work = try Worklist(
            try await things(in: job.list), in: folder, for: task + (isThorough ? "\nthorough" : ""),
            partSize: isThorough ? partSize : 2 * partSize)
        let earlier = work.doneCount
        if earlier > 0 { Terminal.result("goes on after \(earlier) of \(work.count) parts") }
        // With tools, those who have files go through half of the project, though they are only to tell what
        // is in these.
        let needsTools = try await judge.isDeed(task)
        // The 35B wanted every function told, and the reports got as long as the code.
        let request =
            needsTools
            ? task
            : """
                \(task)

                Answer in at most 400 words, even if the task wants everything, because whoever reads the \
                answers of all can't remember more. So tell only what matters most. Only what has to be \
                whole, such as a translation, may be longer.
                """
        var problems: [Int: String] = [:]
        let start = ContinuousClock.now
        // What went wrong gets a second try.
        for index in Array(work.parts.indices) + work.parts.indices where !work.isDone(index) {
            work.refresh(index)
            let part = work.parts[index]
            let count = work.doneCount
            let pace = (ContinuousClock.now - start) / max(count - earlier, 1)
            let left = (pace * (work.count - count))
                .formatted(.units(allowed: [.hours, .minutes], width: .narrow))
            progress = "\(count) of \(work.count) parts are done"
            if count > earlier { progress += ", about \(left) left" }
            progress += ", and the answers so far are in \(work.file.path)"
            answersSoFar = work.answers
            Terminal.step(
                "\(count + 1) of \(work.count)", part.title + (count > earlier ? ", \(left) left" : ""))
            let changesBefore = changeCount
            do {
                let answers = try await isThorough
                    ? thoroughAnswer(to: task, for: part)
                    // These may write whole files.
                    : Worklist.answers(
                        in: send(
                            Errand(
                                task: request, part: part.text, limit: 16_384,
                                mayCallTools: needsTools || !part.hasFiles, known: known(in: part)),
                            for: task))
                let changed = Set(changes.joined().dropFirst(changesBefore).map { realPath(of: $0.file) })
                let things = part.pieces.map(\.thing).filter { changed.contains(realPath(of: url(for: $0))) }
                try work.finish(index, with: answers, changed: Set(things))
            } catch let error where error is CancellationError || error is NobodyToAsk
                || error is Interruption
            {
                throw error
            } catch {
                try Task.checkCancellation()
                Terminal.result(describe(error), .red)
                problems[index] = describe(error)
            }
        }
        let failed = work.parts.indices.filter { !work.isDone($0) }.map { index in
            "\nTwice it didn't work for \(work.parts[index].name): \(problems[index] ?? "")"
        }
        progress = "all parts are done, and only putting the answers in \(work.file.path) in order is left"
        let answers = isThorough ? try await ranked(work.answers, for: task) : work.answers
        try work.write(answers)
        progress = ""
        return """
            \(work.doneCount) of \(work.count) parts are done.\(failed.joined())
            The answers\(isThorough ? ", what matters most first" : ""), also in \(work.file.path):

            \(excerpt(of: answers.joined(separator: "\n"), from: nil, limit: nil).text)
            """
    }

    /// Has a helper do `errand`, a part of `task`. What others have read or looked up doesn't count for them.
    private func send(_ errand: Errand, for task: String) async throws -> String {
        guard let help else { throw CommandError("there are no helpers") }
        let own = (lookUps, reading, looks)
        (lookUps, reading, looks) = (LookUps(request: task), Reading(files: errand.known), Looks())
        isHelping = true
        defer {
            (lookUps, reading, looks) = own
            isHelping = false
        }
        return try await help(errand)
    }

    /// What a helper knows of the files in a part.
    private func known(in part: Worklist.Part) -> [String: Known] {
        part.pieces.reduce(into: [:]) { result, piece in
            guard var known = piece.known else { return }
            let path = realPath(of: url(for: piece.thing))
            // Two pieces can be of the same file.
            if let other = result[path] { known.missing.formIntersection(other.missing) }
            result[path] = known
        }
    }

    /// The task with the text of the file that says it, because not every model copies a long one word for
    /// word. Some put the path of a skill's file into a sentence, but not all helpers have tools to read it.
    private func wholeTask(_ task: String) throws -> String {
        func text(of file: URL) throws -> String {
            try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let file = url(for: task)
        if file.isFile { return try text(of: file) }
        // Chinese, Japanese and Thai don't put spaces between words.
        let mayBeForeign = !task.contains("/") && !task.allSatisfy(\.isASCII)
        guard task.contains(where: \.isWhitespace) || mayBeForeign else {
            throw CommandError("there is no file \(file.path) with the task")
        }
        let skills = Loom.folder.appending(path: "skills").standardizedFileURL.path + "/"
        let named = task.matches(of: #/[~\/][^\s"'`,;:()]*\.md\b/#).map { url(for: String($0.output)) }
        guard let file = named.first(where: { $0.isFile && $0.path.hasPrefix(skills) }) else { return task }
        return try "\(task)\n\n\(text(of: file))"
    }

    /// What the command `list` prints. Some models write down the files themselves instead, which must not
    /// run as programs.
    private func things(in list: String) async throws -> [String] {
        func isFile(_ thing: String) -> Bool {
            let file = url(for: thing)
            return file.isFile || Session.isOne(file)
        }
        // In lines or in one, with or without commas. A command has at least one word that is no file.
        let words = list.split { $0.isWhitespace || $0 == "," }.map(String.init)
        if !words.isEmpty, words.allSatisfy(isFile) { return words }
        let lines = Worklist.lines(of: list)
        if lines.contains(where: isFile) { return lines }
        try await check(list)
        let result = try await Terminal.showing { "listing" } during: {
            try await shell.run(list, in: folder, timeout: .seconds(120), limit: 10_000_000)
        }
        let things = Worklist.lines(of: result.output)
        guard result.status == 0, !things.isEmpty else {
            throw CommandError(
                "list has to be a command that prints the things, one per line, such as ls src/*.py. This "
                    + "one failed or printed none: \(result.output.suffix(1000))")
        }
        // The 35B once had the text of 8 files printed, which would have kept 982 helpers busy for days.
        if things.count > Self.fewThings, things.count(where: isFile) < things.count / 2,
            doubtedLists.insert(list).inserted
        {
            throw CommandError(
                """
                this list has \(things.count) things, and most are no files, such as: \(things[0].prefix(200))
                Each would get a helper of its own, who needs a minute or more. To have files done, call \
                for_each again with only their paths as the list, because the helpers get what is in them. \
                Only if you do mean these things, call it again with the same list.
                """)
        }
        return things
    }

    /// Has one helper answer. Then for each line of that another one, who doesn't know how it came about,
    /// tells whether it is so. Of 36 claims about code the 35B kept 8 of 10 right ones and 2 of 26 wrong
    /// ones. Asked about all of them at once, it let nearly everything pass.
    private func thoroughAnswer(to task: String, for part: Worklist.Part) async throws -> [String] {
        // With tools, those who have files go through half of the project in search of proofs.
        let mayCallTools = !part.hasFiles
        let (means, proof) =
            mayCallTools
            ? ("by looking for yourself", "you saw")
            : ("only from the text above", "the text shows")
        let request = """
            \(task)

            Answer \(means). Another helper checks each line of your answer on its own. So don't leave out \
            what you aren't sure of, say in each line all that belongs to it, and write no headings.
            """
        let claims = Worklist.answers(
            in: try await send(
                Errand(task: request, part: part.text, thought: 1000, mayCallTools: mayCallTools), for: task))
            .filter { !$0.allSatisfy(\.isWhitespace) }
        var rest: [String] = []
        for (index, claim) in claims.enumerated() {
            Terminal.step("Another helper checks \(index + 1) of \(claims.count)", claim)
            // It would only be found right.
            if try await judge.saysNothing(claim, for: task) {
                Terminal.result("says nothing")
                continue
            }
            let question = """
                Another helper got this task:

                \(task)

                This is one of the answers:

                \(claim)

                Many of these are wrong or made up. Try to prove this one wrong, \(means): go through the \
                lines that it is about, with real values. Does it hold? Answer with only one word: yes if \
                \(proof) that it is so, otherwise no.
                """
            let answer = try await send(
                Errand(task: question, part: part.text, thought: 400, mayCallTools: mayCallTools), for: task)
            let holds = answer.split { !$0.isLetter }.first?.lowercased() == "yes"
            Terminal.result(holds ? "holds" : "doesn't hold")
            if holds { rest.append(claim) }
        }
        return rest
    }

    /// What a helper finds wrong with `answer`, which came after `talk`, when it looks for itself. Nil when
    /// that is nothing. It works in a folder of its own, which is gone afterwards. It has the web only if
    /// `mayUseWeb`, so that less of the user's files gets into a search. `talk` may still have some of them,
    /// for which the model itself could search too.
    func objection(to answer: String, after talk: String, mayUseWeb: Bool) async throws -> String? {
        Terminal.step("Another helper checks", "the answer")
        let own = (folder, changes, trial)
        let place = Self.scratchpad.appending(path: "check-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        (folder, trial, isChecking) = (place, nil, true)
        defer {
            (folder, changes, trial) = own
            isChecking = false
            // If this fails, it only lies in the scratchpad.
            try? FileManager.default.removeItem(at: place)
        }
        let web = mayUseWeb ? ", and search the web" : ""
        let task = """
            Such answers are often wrong or made up. Find out whether the last one is, by looking for \
            yourself: write a small program for what it says about code and run it, see the man page or \
            --help of a command, look at this Mac or at the files that it is about\(web). The user works in \
            \(own.0.path). Change nothing there, and write only into your own folder.

            If you see that something in the answer is wrong, write in at most 100 words what that is and \
            what you saw instead. Otherwise answer with only the word none, also when something can't be \
            looked up or proven.
            """
        let errand = Errand(
            task: task, part: "\(talk)\n\nThe last answer: \(answer)", thought: 1000, mayUseWeb: mayUseWeb,
            isCheck: true)
        do {
            let verdict = try await send(errand, for: request)
            // Now and then they write more than that word, or it comes at the end.
            let isWrong = verdict.words.count > 2 ? try await judge.objects(verdict) : false
            Terminal.result(isWrong ? "found something" : "found nothing wrong")
            return isWrong ? verdict : nil
        } catch is Interruption {
            Terminal.result("stopped for what you wrote")
            return nil
        }
    }

    /// What matters most comes first. A helper picks 5 of 20 answers, and others pick from those again. For
    /// one answer alone, the 35B's opinion of how much it matters was hardly better than chance.
    private func ranked(_ answers: [String], for task: String) async throws -> [String] {
        var (best, others) = (answers, [String]())
        while best.count > 5 {
            let groups = (best.count + 19) / 20
            var (picked, left) = ([String](), [String]())
            for index in 0..<groups {
                let group = Array(best[(index * best.count / groups)..<((index + 1) * best.count / groups)])
                Terminal.step("Another helper compares", "\(group.count) answers")
                let list = zip(1..., group).map { "\($0). \($1)" }.joined(separator: "\n")
                let request = """
                    These are answers to this request:

                    \(task)

                    Which 5 of them have to be known first? Compare them, and answer with only their \
                    numbers, the most important one first.
                    """
                let answer = try await send(Errand(task: request, part: list, mayCallTools: false), for: task)
                var seen: Set<Int> = []
                let chosen = answer.split { !$0.isNumber }.compactMap { Int($0) }
                    .filter { 1...group.count ~= $0 && seen.insert($0).inserted }.prefix(5)
                picked += chosen.map { group[$0 - 1] }
                left += zip(1..., group).filter { !chosen.contains($0.0) }.map(\.1)
            }
            (best, others) = (picked, left + others)
        }
        return best + others
    }

    // MARK: - Web

    /// Searches or opens a page, unless the model did the same before, has had its share or fails again and
    /// again. A page that the user named is free.
    private func lookUp(
        _ what: String, isSearch: Bool = false, isFree: Bool = false, action: () async throws -> String
    ) async throws -> String {
        let isNew = !lookUps.tried.contains(what.words)
        guard isNew, isFree || lookUps.hasRoom else {
            lookUps.refused += 1
            let reason = isNew ? "that was enough looking up for this request" : "you already tried this"
            throw CommandError(lookUps.areInVain ? reason : "\(reason); go on with what you found")
        }
        lookUps.tried.insert(what.words)
        do {
            let text = try await action()
            (lookUps.failuresInARow, lookUps.isOffline, lookUps.hasFound) = (0, false, true)
            if !isFree { lookUps.count += 1 }
            // Otherwise the model tries further ones, and thinks about each.
            let isLast = lookUps.count == lookUps.limit
            return text + (isLast ? "\n\n[This was the last search or page. Go on with what you have.]" : "")
        } catch {
            lookUps.failuresInARow += 1
            // The address of the search is surely right, but that of a page may be wrong.
            let signs: [URLError.Code] =
                [.notConnectedToInternet] + (isSearch ? [.cannotFindHost, .dnsLookupFailed] : [])
            lookUps.isOffline = (error as? URLError).map { signs.contains($0.code) } ?? false
            throw error
        }
    }

    private func search(_ search: WebSearch) async throws -> String {
        // Only the first search decides, or the model would get out of the limit when it reaches it.
        let isResearch = search.thorough == true && lookUps.count == 0
        if isResearch { lookUps.limit = LookUps.researchLimit }
        Terminal.step(isResearch ? "Research on the web" : "Search the web for", search.query)
        return try await lookUp(search.query, isSearch: true) {
            let results = try await Terminal.showing { "searching" } during: {
                try await web.search(
                    search.query, for: lookUps.request, known: lookUps.knownPages, size: partSize)
            }
            knownText += results.text
            lookUps.knownPages.formUnion(results.pages)
            // The model has all of these, so opening them would be the same again.
            for page in results.wholePages { lookUps.tried.insert(key(of: page, from: nil).words) }
            return results.text
        }
    }

    private func key(of page: String, from offset: Int?) -> String { "\(page) \(offset ?? 1)" }

    private func open(_ part: PagePart) async throws -> String {
        Terminal.step("Open", "\(part.url)\(part.offset.map { ", from line \($0)" } ?? "")")
        guard let address = URL(string: part.url) else {
            throw CommandError("this isn't an address")
        }
        let site = part.url.replacing(#/^https?:\/\/(?:www\.)?|\/?(?:#.*)?$/#, with: "")
        let isFree = lookUps.request.contains(site)
        return try await lookUp(key(of: part.url, from: part.offset), isFree: isFree) {
            if let document, document.place == address, part.offset != nil {
                return excerpt(of: document.text, from: part.offset, limit: nil).text
            }
            // An address that the model made up could carry away what it has seen.
            if hasSeenFiles, !knownText.contains(site), hasRoomForData(site) {
                try await approve("This address may carry data from your files. Open it?")
            }
            let text = try await Terminal.showing { "loading" } during: { try await web.read(address) }
            document = (address, nil, text)
            knownText += text
            return excerpt(of: text, from: part.offset, limit: nil).text
        }
    }

    /// Whether more fits into an address than names: behind a question mark, or in a long piece of it.
    private func hasRoomForData(_ site: String) -> Bool {
        // Letters outside ASCII take up to nine characters each.
        let site = site.removingPercentEncoding ?? site
        return site.contains("?") || site.count > 120
            || site.split { "/.:()".contains($0) }.contains { $0.count >= 40 }
    }

    // MARK: - Skills

    private func learn(_ choice: SkillChoice) throws -> String {
        Terminal.step("Skill", choice.name)
        guard let skill = skills.first(where: { $0.name == choice.name }) else {
            throw CommandError("there is no such skill")
        }
        // The skills that come with loom name their files as in ~/loom.
        return try String(contentsOf: skill.file, encoding: .utf8)
            .replacing("~/loom/", with: "\(Loom.folderPath)/")
            + "\n[Its files are in \(skill.file.deletingLastPathComponent().path), so use their full paths.]"
    }

    // MARK: - Helpers

    /// A check isn't worth a question, unless the user wants to decide about every step. And when nobody is
    /// there, only something that was to be done has to end for lack of a permission: an answer can be found
    /// in another way.
    private func checkMayAsk() async throws {
        if isChecking ? Terminal.isManual : Terminal.isInteractive { return }
        if !isChecking, try await judge.wantsChange(request) { return }
        throw CommandError(
            "this needs the user's permission, and they aren't asked for that now; look in another way that "
                + "changes nothing")
    }

    private func approve(_ question: String) async throws {
        try await checkMayAsk()
        switch try await Terminal.confirm(question) {
        case .yes: break
        case .no(let wish) where wish.isEmpty: throw CancellationError()
        case .no(let wish): throw Refusal(wish: wish)
        }
    }

    private func url(for path: String) -> URL {
        let full = (path as NSString).expandingTildeInPath
        let file = URL(filePath: full, relativeTo: folder).standardizedFileURL
        if let trial, !file.exists, isInside([folder], file) {
            let own = trial.place.appending(path: pathInFolder(of: file))
            if own.exists { return own }
        }
        // macOS puts a narrow space before AM and PM in the names of screenshots. Models write a plain one.
        let screenshot = URL(filePath: file.path.replacing(#/ (?=[AP]M[. ])/#, with: "\u{202F}"))
        return !file.exists && screenshot.exists ? screenshot : file
    }

    private func name(of file: URL) -> String {
        let start = folder.path + "/"
        return file.path.hasPrefix(start)
            ? String(file.path.dropFirst(start.count)) : (file.path as NSString).abbreviatingWithTildeInPath
    }
}

extension String {
    /// Its lines, without what ends them: one character, or two in a file from Windows.
    var lines: [Substring] {
        utf8.split(separator: 10, omittingEmptySubsequences: false)
            .map { Substring($0.last == 13 ? $0.dropLast() : $0) }
    }

    /// The same text with lines that end as those of `file`. The model doesn't see how they do.
    fileprivate func withLines(as file: String) -> String {
        file.contains("\r\n") ? replacing("\n", with: "\r\n") : self
    }
}
