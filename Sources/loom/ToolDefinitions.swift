import MLXLMCommon

extension Tools {
    /// What a helper is told about its tools.
    func helperDefinitions(withWeb: Bool) -> [JSONValue] {
        Self.files + Self.search + [Self.shell(timeout: "Seconds until it is stopped, by default 120")]
            + (withWeb ? Self.web : []) + sight
    }

    private var sight: [JSONValue] { canSee ? [Self.look] : [] }

    /// What the model is told about its tools.
    var definitions: [JSONValue] {
        let shell = Self.shell(
            timeout: "Seconds to wait for it, by default 120. What takes longer goes on in the background")
        let definitions = Self.files + Self.search + [shell, Self.monitor] + Self.web + sight
            + [Self.forEach] + (canAsk ? [Self.question] : [])
        guard !skills.isEmpty else { return definitions }
        let list = skills.map { "\n- \($0.name): \($0.purpose)" }.joined()
        let skill = Self.tool(
            "skill",
            "Get the user's instructions for a certain kind of work. When the request is of a kind in this "
                + "list, call this before anything else, then do as the instructions say:\(list)",
            required: ["name": .choice(skills.map(\.name), "The skill")])
        return definitions + [skill]
    }

    private static let look = tool(
        "look_at_picture",
        "See a picture: a photo, a screenshot, a drawing. To make out something small in it, look again at "
            + "only that area, which you then see enlarged.",
        required: ["path": .string("The file, relative to the current folder")],
        optional: [
            "area": .string("Left,top,right,bottom of the part to see, each from 0 to 1000 of the picture")
        ])

    private static func shell(timeout: String) -> JSONValue {
        tool(
            "run_shell_command",
            "Run a command in zsh on this Mac and return its output. Rather use the other tools to read, "
                + "find, write and change files. Each command starts in the current folder and gets no "
                + "input. The programs are the BSD ones, so there is no grep -P. The user's own functions "
                + "and aliases aren't there, but what they do stands in ~/.zshrc. Of a long output you get "
                + "both ends, and the path of a file with all of it. Something that has to keep running "
                + "gets a & at its end.",
            required: ["command": .string("The command")],
            optional: ["timeout": .integer(timeout)])
    }

    private static let monitor = tool(
        "monitor",
        "Wait for a command that goes on in the background, such as a big copy, a download or a long build, "
            + "until it ends or writes a certain text. This costs nothing, however long it takes, so don't "
            + "start the command again and don't look after it yourself. Returns what is new in its output.",
        required: ["id": .integer("The number that run_shell_command gave for it")],
        optional: [
            "until": .string("Wait only until it writes this text, such as ready"),
            "timeout": .integer("Seconds to wait at most, by default 3600, or 600 with until"),
        ])

    private static let forEach = tool(
        "for_each",
        "Have the same done with each of many things, such as reviewing, translating or checking all files "
            + "of a project. One call does them all, also thousands: every few files, or each thing that "
            + "is no file, go to a new helper, who gets the text of the files and has your tools. So "
            + "nothing is skipped or forgotten, however long it takes. Returns the answers of all, and "
            + "keeps them in a file, in the order of the list. So for a long text, such as documentation, "
            + "have each helper answer with its part just as it should stand there. Then write only what "
            + "goes before, and add that file with cat >>, instead of writing all of it again. After it "
            + "was stopped, a call with the same task goes on from there, also with another list.",
        required: [
            "list": .string(
                "A command that prints the things, one per line, such as find src -name '*.py'. Of files it "
                    + "prints only the paths, as the helpers get what is in them. They are done in that "
                    + "order, and what is printed twice only once, so don't sort them."),
            "task": .string(
                "What to do with each and what to answer, or the path of a file that says it. The helpers "
                    + "know nothing of the conversation, so tell them all that matters."),
        ],
        optional: [
            "thorough": .boolean(
                "Only when the skill that you follow says so. Another helper then tries to prove each line "
                    + "of an answer wrong, which takes many times as long. You get only those that hold, "
                    + "what matters most first.")
        ])

    private static let files = [
        tool(
            "read_file",
            "Read a text file, a PDF, a Word document or the text in a picture, or list what a folder has. "
                + "You get up to 2,000 lines at once. Rather read one large piece than many small ones, and "
                + "use grep to find something in a long file.",
            required: ["path": .string("The file or folder, relative to the current folder")],
            optional: ["offset": .integer("First line to read"), "limit": .integer("How many lines")]),
        tool(
            "write_file",
            "Create a file, or replace everything in one that you have read. To change a part of a file use "
                + "edit.",
            required: [
                "path": .string("The file, relative to the current folder"),
                "content": .string("The whole text of the file"),
            ]),
        tool(
            "edit", "Replace a piece of text in a file.",
            required: [
                "path": .string("The file, relative to the current folder"),
                "old_string": .string("The text to replace, copied exactly, with enough lines to be unique"),
                "new_string": .string("The text to put in its place"),
            ],
            optional: ["replace_all": .boolean("Replace it everywhere in the file")]),
    ]

    private static let search = [
        tool(
            "glob",
            "Find files and folders by their names, whatever their capitals and accents. Leaves out what is "
                + "hidden or in .gitignore.",
            required: ["pattern": .string("Such as **/*.swift or src/**/*.{ts,tsx}")],
            optional: ["path": .string("The folder to look in, by default the current one")]),
        tool(
            "grep",
            "Search the contents of text files. Returns the files with the lines that match and their "
                + "numbers. Leaves out what is hidden or in .gitignore, and PDFs and Word documents.",
            required: ["pattern": .string("A regular expression, or plain text")],
            optional: [
                "path": .string("The file or folder to search, by default the current one"),
                "include": .string("Only files like this, such as *.swift or *.{ts,tsx}"),
            ]),
    ]

    private static let question = tool(
        "ask_user",
        "Ask the user a question and get the answer, instead of writing it in your reply. For what only they "
            + "can tell: what they want or like, or which of several ways to take. They choose from your "
            + "answers or write their own. Ask before you begin, as nobody may be there later, and one "
            + "thing at a time. Don't ask what you can find out yourself, nor whether you may do something.",
        required: [
            "question": .string("The question, in the user's language"),
            "options": .list(
                "Two to five short answers to choose from. If you recommend one, put it first and add "
                    + "(Recommended)."),
        ])

    private static let web = [
        tool(
            "web_search",
            "Search the web, which knows nothing of the user's own computers, network, files and projects. "
                + "Returns titles, addresses and short excerpts, and from the first pages the text that fits "
                + "the query best. Use plain words: with quotes it finds only pages that have "
                + "exactly those. Pages seldom have the exact answer, so put it together from what they "
                + "have. For one request you get \(LookUps.quickLimit) searches and pages together, so "
                + "choose them well.",
            required: [
                "query": .string("What to search for. If a name looks misspelled, take the likely one.")
            ],
            optional: [
                "thorough": .boolean(
                    "Set it with the first search, and only when the user asks for thorough research or "
                        + "for a report from many sources: you then get \(LookUps.researchLimit)")
            ]),
        tool(
            "web_fetch",
            "Read the text of a web page, when what the search gave from it isn't enough. Long pages come in "
                + "parts.",
            required: ["url": .string("The address")],
            optional: ["offset": .integer("First line to read")]),
    ]

    private enum Parameter {
        case string(String), integer(String), boolean(String), list(String)
        case choice([String], String)

        var schema: JSONValue {
            switch self {
            case .string(let text): .object(["type": .string("string"), "description": .string(text)])
            case .integer(let text): .object(["type": .string("integer"), "description": .string(text)])
            case .boolean(let text): .object(["type": .string("boolean"), "description": .string(text)])
            case .list(let text):
                .object([
                    "type": .string("array"), "items": .object(["type": .string("string")]),
                    "description": .string(text),
                ])
            case .choice(let values, let text):
                .object([
                    "type": .string("string"), "enum": .array(values.map { .string($0) }),
                    "description": .string(text),
                ])
            }
        }
    }

    private static func tool(
        _ name: String, _ description: String, required: [String: Parameter],
        optional: [String: Parameter] = [:]
    ) -> JSONValue {
        let properties = required.merging(optional) { first, _ in first }.mapValues(\.schema)
        let parameters: JSONValue = .object([
            "type": .string("object"),
            "properties": .object(properties),
            "required": .array(required.keys.sorted().map { .string($0) }),
        ])
        return .object([
            "type": .string("function"),
            "function": .object([
                "name": .string(name), "description": .string(description), "parameters": parameters,
            ]),
        ])
    }
}
