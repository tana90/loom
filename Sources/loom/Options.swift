import Foundation
import MLXLMCommon
import Network

struct UsageError: Error {
    let message: String
}

struct Options: Sendable {
    static let usage = """
        usage: loom init [folder]             set loom up, once, in your home folder or in another one
               loom pull <model> [folder]     download a model from Hugging Face
               loom agent [model] [options]   talk to a model here and let it work in this folder
               loom <folder> [options]        the same, in that folder
               loom serve [model] [options]   start a model for other programs
               loom list                      show the models that you have
               loom where                     show the folder with all that loom keeps
               loom key                       open your conversations on a Mac without iCloud Keychain
               loom update                    get the latest loom; settings, models and the rest stay
               loom reskill                   put back the skills that come with loom; your own stay
               loom --version                 show which loom this is

        loom keeps everything in one folder: models, settings, skills and conversations. This is
        \(Loom.folderName)
        To keep it on another disk, type loom init and a space, drag the disk from the Finder into this
        window, and press enter. loom makes its folder there, or takes the one that is there already.
        It doesn't move anything. To bring along what you have, first copy the folder loom to that disk.

        A model is started by its name in the list or by a part of it that no other name has.
        With only one model the name can be left out. One kept elsewhere is started by its path, such as
        /Volumes/Disk/<model>, or by its address on the network, smb://server/share/<model>.
        Looms that run at the same time share one model in memory, the one that the first was started with.
        Models are downloaded to \(Loom.folderName)/models, unless pull gets another folder or address.
        To pull from an owner other than mlx-community, write <owner>/<model>.

        \(Loom.folderName)/config.json keeps the options below that have a value, --context for example.
        \(Loom.folderName)/AGENTS.md tells the agent who it is and how to work, and the skills it can turn to
        are in \(Loom.folderName)/skills/<name>/SKILL.md.

          --port <number>     port to listen on (default 5666)
          --host <address>    address to listen on (default 127.0.0.1, only this Mac)
                              0.0.0.0 opens it to the whole network, without a password
          --context <tokens>  longest prompt and reply together (default 65536)
          --cache <GB>        space on disk for what models have read, so that after a restart they go on
                              without reading it again (default 3, 0 for none)
          --think             serve: let the model reason before it answers (slower)
          --force             load the model even when there isn't enough memory for it
          -p <request>        agent: do this and leave; piped text is added to it
        """

    static let everyAddress = "0.0.0.0"
    static let thisMac = "127.0.0.1"
    /// What config.json says until the user changes it.
    static let settings = """
        {
          "cache": 3,
          "context": 65536,
          "host": "\(thisMac)",
          "port": 5666
        }

        """

    var model: URL
    var host = Self.thisMac
    var port: NWEndpoint.Port = 5666
    var contextLimit = 65_536
    var cacheGigabytes = 3
    var thinking = false
    var isForced = false
    var request: String?

    var modelID: String { model.lastPathComponent }
    /// Whether only programs on this Mac can connect.
    var isPrivate: Bool { host == Self.thisMac }

    /// Without a name in `arguments` the model is the one that other looms have at work.
    init(arguments: ArraySlice<String>, isForAgent: Bool = false, modelAtWork: URL? = nil) throws {
        let settings = try Loom.text(of: "config.json", orNew: Self.settings)
        // The command line comes after the file, and so wins.
        var remaining = try Self.arguments(from: settings) + arguments
        var name = ""
        do {
            while let argument = remaining.popFirst() {
                switch argument {
                case "--host": host = try Self.value(of: argument, in: &remaining) { $0 }
                case "--port": port = try Self.value(of: argument, in: &remaining) { NWEndpoint.Port($0) }
                case "--context": contextLimit = try Self.value(of: argument, in: &remaining, as: Self.count)
                case "--cache":
                    cacheGigabytes = try Self.value(of: argument, in: &remaining) {
                        $0 == "0" ? 0 : Self.count($0)
                    }
                case "--think": thinking = true
                case "--force": isForced = true
                case "-p" where isForAgent: request = try Self.value(of: argument, in: &remaining) { $0 }
                case _ where argument.hasPrefix("-") || !name.isEmpty:
                    throw UsageError(message: "unexpected argument '\(argument)'")
                default: name = argument
                }
            }
        } catch let error as UsageError where remaining.count >= arguments.count {
            throw CommandError("\(Loom.folderName)/config.json: \(error.message)")
        }
        if name.isEmpty, let modelAtWork {
            model = modelAtWork
        } else {
            model = try Models.folder(for: name)
        }
    }

    /// What ~/loom/config.json says, as options of the command line.
    private static func arguments(from settings: String) throws -> ArraySlice<String> {
        do {
            let settings = try JSONDecoder().decode([String: JSONValue].self, from: Data(settings.utf8))
            return settings.flatMap { name, value in
                switch value {
                case .bool(let isOn): isOn ? ["--\(name)"] : []
                case .string(let text): ["--\(name)", text]
                case let number: ["--\(name)", "\(number.anyValue)"]
                }
            }[...]
        } catch let error as DecodingError {
            var problem = "it has to look like {\"context\": 65536}"
            if case .dataCorrupted(let context) = error,
                let place = (context.underlyingError as NSError?)?.userInfo[NSDebugDescriptionErrorKey]
            {
                problem = "\(place)"
            }
            throw CommandError("\(Loom.folderName)/config.json: \(problem)")
        }
    }

    private static func value<Value>(
        of option: String, in remaining: inout ArraySlice<String>, as parse: (String) -> Value?
    ) throws -> Value {
        guard let text = remaining.popFirst(), let value = parse(text) else {
            throw UsageError(message: "\(option) needs a valid value")
        }
        return value
    }

    private static func count(_ text: String) -> Int? {
        Int(text).flatMap { $0 > 0 ? $0 : nil }
    }
}
