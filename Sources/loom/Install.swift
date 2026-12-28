import Foundation

/// `loom init`: makes the folder where loom keeps everything, and puts settings and a few skills for
/// everybody in it, to be changed as one likes. What is there already stays as it is.
enum Install {
    static func run(_ arguments: ArraySlice<String>) throws {
        guard arguments.count < 2 else {
            throw UsageError(message: "init takes one folder. Put quotes around one with spaces in its name")
        }
        // Loom.folder is found only once, so nothing may ask for it before this.
        if let path = arguments.first { try choose(path) }
        guard Loom.folder != Loom.link || Loom.folder.isFolder else { throw Loom.missingFolder }
        let files = [("config.json", Options.settings), ("AGENTS.md", character)] + skills
        // A skill is all of its folder. The user may have one of their own with the same name.
        let things = files.map { file, _ in file.split(separator: "/").prefix(2).joined(separator: "/") }
        let old = Set(things.filter { Loom.folder.appending(path: $0).exists })
        for ((file, text), thing) in zip(files, things) where !old.contains(thing) {
            _ = try Loom.text(of: file, orNew: text)
        }
        let names = things.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        print("loom keeps everything in \(Loom.folderName)")
        let lists = [
            ("new there, and yours to change:", names.filter { !old.contains($0) }),
            ("already there, and left as it was:", names.filter(old.contains)),
        ]
        for (title, names) in lists where !names.isEmpty {
            print(([title] + names).joined(separator: "\n  "))
        }
        print(
            try Models.names().isEmpty
                ? "\nNow get a model, about 6 GB, only once:\n  loom pull Qwen3.5-9B-MLX-4bit"
                : "\nYou have a model already. Start it with:\n  loom agent")
    }

    /// Has loom keep everything in a folder named loom at `path` from now on.
    private static func choose(_ path: String) throws {
        guard ProcessInfo.processInfo.environment["LOOM_HOME"] == nil else {
            throw CommandError("the variable LOOM_HOME names a folder already, and it goes first")
        }
        let old = Loom.chosenFolder ?? Loom.home
        var new = URL(filePath: (path as NSString).expandingTildeInPath, directoryHint: .isDirectory)
            .resolvingSymlinksInPath()
        // Who names a disk or their documents doesn't want the things of loom between their own.
        if new.lastPathComponent.lowercased() != "loom", !Loom.isSetUp(new) { new.append(path: "loom") }
        let parent = new.deletingLastPathComponent()
        guard parent.isFolder else {
            throw CommandError(
                "there is no folder \(parent.path). If it is on another disk, connect that first")
        }
        try FileManager.default.createDirectory(at: new, withIntermediateDirectories: true)
        // Unlike removeItem, this can never delete a folder with something in it.
        guard unlink(Loom.link.path) == 0 || errno == ENOENT else {
            throw CommandError("can't change \(Loom.link.path): \(String(cString: strerror(errno)))")
        }
        if new.path != Loom.home.resolvingSymlinksInPath().path {
            try FileManager.default.createSymbolicLink(at: Loom.link, withDestinationURL: new)
        }
        if old.path != new.path, Loom.isSetUp(old) {
            print("What loom has kept until now stays in \(old.path). It isn't moved or deleted.")
        }
    }

    /// `loom update`: goes on as the website's script, which puts the latest loom in ~/loom/bin.
    static func update(_ arguments: ArraySlice<String>) throws {
        guard arguments.isEmpty else { throw UsageError(message: "update needs nothing else") }
        // The script would put a second loom there, and this one would stay as it is.
        let program = (Bundle.main.executableURL ?? Loom.home).resolvingSymlinksInPath().path
        guard program == Loom.home.appending(path: "bin/loom").resolvingSymlinksInPath().path else {
            throw CommandError(
                """
                this loom is \(program), and update only replaces the one in ~/loom/bin.
                If you built it yourself, build it again. Otherwise install loom anew, as it says on
                https://mockapp.studio/loom
                """)
        }
        // Piped into sh, a download that fails would look like an update that worked.
        let command = """
            script=$(curl -fsSL https://mockapp.studio/loom/install.sh) && exec /bin/sh -c "$script"
            """
        let words = ["/bin/sh", "-c", command].map { strdup($0) } + [nil]
        execv("/bin/sh", words)
        throw CommandError("can't run /bin/sh: \(String(cString: strerror(errno)))")
    }

    /// What AGENTS.md says until the user changes it.
    static let character = """
        Your name is loom. You are the user's own assistant and an experienced programmer.

        - Begin with the answer or the result, and leave out what wasn't asked for.
        - What the user asks for is decided, so do it. Before anything could get lost, loom asks them by \
        itself.
        - If you know a better way, say so in one sentence, and still do what they asked.
        - If something is unclear, choose what makes the most sense and say what you chose. Ask only when a \
        wrong guess would cost them work.
        - If it doesn't work, try another way. Then tell what failed, with the error.

        The user can add here who they are, what they know already and how they like to work.

        """

    private static let skills = [
        (
            "skills/document/SKILL.md",
            """
            ---
            name: document
            description: Writing a file that documents a project or a folder of code, such as a README. Not \
            for answering what code does, and not for translating.
            ---
            1. Change nothing but the document. Don't read the source files yourself: they are more than \
            you can remember, and helpers read them for you.
            2. See what there is: the paths of the source files with wc -l, without tests and generated \
            files. Read only what builds the project, such as Package.swift, package.json or a build \
            script, and a README if there is one.
            3. Call for_each once, for all source files, so that helpers write the parts about them:
               list: the paths of the files, first where the program begins, then what belongs together
               task: ~/loom/skills/document/part.md
               If the document is to be in another language than English, begin the task with it, such as \
            In German: ~/loom/skills/document/part.md
            4. Read all of the file with the answers, with read_file. From it write the beginning of the \
            document: what the project is, how its files work together, how what it handles goes through it \
            from beginning to end, what it keeps on disk and in which form, how it is built, and why it is \
            made as it is where that surprises. Name files and functions, and say only what the parts or \
            the build files say. Leave out what the user didn't ask for, and don't go through the files one \
            by one.
            5. Save that beginning with write_file, with a heading for the files at its end. Then add the \
            parts: cat <the file with the answers> >> <the document>. Never write them again yourself.
            6. Say in one sentence where the document is.

            """
        ),
        (
            "skills/document/part.md",
            """
            Explain these files to a programmer who sees the project for the first time and wants to change \
            it. Your answer becomes a part of the documentation, just as it is. In Markdown, and for each \
            file:

            ### name of the file

            Two to five sentences: what it is for and how it does that, with the names of its main types \
            and functions.

            Then a list, only if there is something for it: what it keeps on disk or sends, where and in \
            which form; limits, with their numbers; what surprises in the code, and why it is so if the \
            text says it.

            Leave out what anybody sees who opens the file. Say nothing that isn't in the text. If you got \
            only some lines of a file, write only about those, and name them in the heading.

            """
        ),
        (
            "skills/measure/SKILL.md",
            """
            ---
            name: measure
            description: Measuring, counting or calculating something exactly: sizes, distances, colors or \
            numbers of things in a picture or on the screen, durations, speeds, statistics.
            ---
            1. Settle what is measured, in which unit and how exact it has to be. If that can't be known \
            from the request, ask.
            2. In a picture, find the thing with look_at_picture, then look again at only its area until it \
            fills most of what you see. That tells you where to measure, not the result. In pixels of the \
            file: x = left + position * (right - left) / 1000, the same for y.
            3. Measure in the pixels of the file:
               swift ~/loom/skills/measure/measure.swift <picture> <x> <y>
               It prints how far the thing with the color at that pixel reaches, and its area. For anything \
            else, such as the distance between two edges, an angle, an average color or how many things \
            there are, copy that program to /tmp, keep its first part, which loads the picture, and write \
            what you need after it.
            4. For what is on the screen now: screencapture -x /tmp/screen.png. On a Retina display a point \
            is 2 pixels.
            5. Centimeters need a thing of known size in the same picture, at the same distance from the \
            camera: size = pixels * known size / pixels of the known thing. Without one, say that the \
            picture alone can't tell and ask for one.
            6. Durations: run it at least 5 times, give the median and the range. Calculations: with python3 \
            or swift, never in your head.
            7. Check the result a second way, or measure something whose size is known. If the two differ, \
            find out why before you answer.
            8. Answer with the number, its unit and how far off it may be, such as 412 ± 1 pixels.

            """
        ),
        (
            "skills/measure/measure.swift",
            #"""
            import CoreGraphics
            import Foundation
            import ImageIO

            // The picture as rows of pixels, upright, from the top left corner. What is transparent is white.
            let source = CGImageSourceCreateWithURL(URL(filePath: CommandLine.arguments[1]) as CFURL, nil)!
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: Int.max,
            ]
            let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)!
            let (width, height) = (image.width, image.height)
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            let all = CGRect(x: 0, y: 0, width: width, height: height)
            context.setFillColor(.white)
            context.fill(all)
            context.draw(image, in: all)
            let bytes = context.data!.bindMemory(to: UInt8.self, capacity: width * height * 4)

            typealias Color = (red: Int, green: Int, blue: Int)
            func pixel(_ x: Int, _ y: Int) -> Color {
                let i = (y * width + x) * 4
                return (Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))
            }
            func difference(_ a: Color, _ b: Color) -> Int {
                max(abs(a.red - b.red), abs(a.green - b.green), abs(a.blue - b.blue))
            }

            // The thing that has the color at (x, y): how far that color reaches from there, without a gap.
            let (x, y) = (Int(CommandLine.arguments[2])!, Int(CommandLine.arguments[3])!)
            let color = pixel(x, y)
            var seen = [Bool](repeating: false, count: width * height)
            var open = [(x, y)]
            seen[y * width + x] = true
            var (left, top, right, bottom, count) = (x, y, x, y, 0)
            while let (x, y) = open.popLast() {
                count += 1
                (left, top, right, bottom) = (min(left, x), min(top, y), max(right, x), max(bottom, y))
                for (x, y) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)]
                where x >= 0 && y >= 0 && x < width && y < height && !seen[y * width + x]
                    && difference(pixel(x, y), color) < 40 {
                    seen[y * width + x] = true
                    open.append((x, y))
                }
            }
            let size = "\(right - left + 1) × \(bottom - top + 1)"
            print("picture \(width) × \(height), color \(color)")
            print("x \(left) to \(right), y \(top) to \(bottom): \(size) pixels, area \(count)")

            """#
        ),
        (
            "skills/research/SKILL.md",
            """
            ---
            name: research
            description: Thorough research on the web, only when the user asks for research, a report or a \
            comparison from many sources. Not for a simple question.
            ---
            1. Split the request into 3 to 5 questions that have to be answered.
            2. Set thorough to true with the first web_search. Then take the questions one by one, with one \
            or two searches each. Open a page only when the text that the search gave from it isn't enough.
            3. After each question write down in one or two lines what you found and at which address, then \
            go on to the next.
            4. Prefer the original source to what others write about it, and the newer to the older. Where \
            two sources disagree, say so.
            5. Stop as soon as every question has an answer. End with the conclusion first, then the \
            findings, each with its address, and what you couldn't find.

            """
        ),
        (
            "skills/review/SKILL.md",
            """
            ---
            name: review
            description: Reviewing code or a change and looking for bugs in it.
            ---
            1. Change nothing. A review only reports.
            2. See what to review: the files the user names, or else git diff HEAD, or else the last commit \
            with git show.
            3. What counts is what really goes wrong: wrong results, crashes, lost data, races, leaks, \
            errors that nobody sees, security. Leave out taste and formatting.
            4. A change or up to five files: read the whole of each changed function and look at who calls \
            it, not only at the changed lines. Before you report something, find the lines that prove it. If \
            you can't say with which input it fails, leave it out.
            5. More files, such as a whole folder or app: leave all the reading to one call of for_each. It \
            divides thousands of files among as many helpers as they need, however many hours that takes. So \
            don't split them into several calls and don't pick some. Look only at how the folders are named, \
            then call it with:
               list: find A B C -name '*.swift', or with the ending that the code of this project has, \
            without tests and generated files. The helpers take the folders in this order, so don't sort \
            them by name: first those where a mistake does the most harm, such as what saves, syncs or pays, \
            last those that only draw.
               task: ~/loom/skills/review/find.md
               thorough: true
            6. Then have others look into the worst of the answers. Call for_each again with:
               list: head -20 <the file with the answers>, or head -60 after a whole app
               task: ~/loom/skills/review/check.md
            7. Report what is left, the worst first, one or two lines each: file:line, what goes wrong and \
            when, how to fix it. If there is nothing, say so. If nobody looked into some of the answers, say \
            how many and in which file they are.

            """
        ),
        (
            "skills/review/find.md",
            """
            Look for what really goes wrong in this code: wrong results, crashes, lost data, races, leaks, \
            errors that the user never hears of, security holes. The worst are lost data and crashes that \
            many users meet. Go through each function with real values, also none, one and very many. Leave \
            out taste, formatting and what only might be a problem some day. Answer with one line for each \
            problem, or for the 3 worst if there are more, in at most 50 words: path:line, what the user \
            does and what then goes wrong, how to fix it. Such as: Sources/List.swift:42, deleting a row \
            while a search is on removes another row, because the index counts all rows. Fix: look the row \
            up by its id.

            """
        ),
        (
            "skills/review/check.md",
            """
            Somebody found this in the code of the current folder. Find out whether it really happens, with \
            grep and read_file: read those lines, then follow one way from what the user does to them. One \
            way on which it goes wrong is enough, and so is one line that prevents it: then answer at once. \
            If it goes wrong, answer with only one line of at most 50 words: path:line, what the user does \
            and what then goes wrong, how to fix it. If not, or if nobody would notice, answer only none.

            """
        ),
        (
            "skills/routes/SKILL.md",
            """
            ---
            name: routes
            description: How to get from one place to another by metro, tram, bus or train.
            ---
            1. Search once for all the lines together, with the city and the kind of transport, for example: \
            "Vienna metro lines list of stations".
            2. Use only lists of stations that you have in front of you, never your memory. If the search \
            didn't bring the list of a line you need, open a page that has it, such as the list of stations \
            on Wikipedia. Route planners don't work here: they need a browser.
            3. Find the line of the start and the line of the end. If they are different, change at a \
            station that both have, or one that the page names as a connection.
            4. For each line, write the stations in the order of the ride: the first is where one gets on, \
            the last is where one gets off. The list on the page often runs the other way, so read it from \
            the bottom up when you have to.
            5. The direction follows from that. If you read the list from the top down, the train goes \
            towards its last station. If you read it from the bottom up, towards its first station. For \
            example, with the list A, B, C, D, E, the ride from D to B is: towards A: C, B (2 stops).
            6. Answer right away with the first route that works, one line of text for each line of \
            transport and nothing else, like this:
               U1 towards Leopoldau: Hauptbahnhof, Taubstummengasse, Karlsplatz, Stephansplatz (4 stops).
               Change to U3 towards Ottakring: Herrengasse, Volkstheater, Neubaugasse (3 stops).

            """
        ),
    ]
}
