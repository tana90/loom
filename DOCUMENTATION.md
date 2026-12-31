# loom

loom is a single-program local AI for your Mac: it downloads language and vision models from Hugging Face, runs them on the GPU through Apple's MLX, and offers them in two ways: an interactive terminal agent that can read, write and run things on your behalf, extended by skills, and an OpenAI-shaped HTTP server (`GET /v1/models`, `POST /v1/chat/completions`). Any number of looms can run at the same time, and all of them share one model in memory. Everything loom writes lives under `~/loom`.

## How it is built

The whole program is one Swift executable target (`Package.swift`, swift-tools-version 6.2, macOS 26) with three dependencies:

- **mlx-swift** and **mlx-swift-lm** (pinned to a revision, because 3.33.0, the newest release when it was pinned, "can't load Qwen4") provide the model runtime: `MLX`, `MLXLLM`, `MLXLMCommon`, `MLXNN`, `MLXVLM`. MiniCPM5 with experts, which that revision can't load either, is in loom itself (`MiniCPM5.swift`).
- **swift-transformers** provides `Tokenizers`, which turns text into tokens and applies a model's chat template.

**highlight.js**, which colors code, is in `Vendor/highlight.js` as its authors publish it on npm (`@highlightjs/cdn-assets`, the file with the common languages). `Package.swift` puts it into the executable as the section `__TEXT,__highlight`. For another version, replace the file and its `LICENSE`, and build anew.

`build.sh` compiles MLX's Metal kernels into `.build/mlx.metallib` and passes its path to `Package.swift` in `LOOM_KERNELS`: the `-sectcreate __TEXT __metallib` linker flag there embeds the compiled kernel library inside the executable, so `bin/loom` is one file that needs nothing beside it. In Xcode, without that variable, MLX loads its kernels from its own resource bundle instead.

`release.sh` rebuilds in a nameless folder (`/private/tmp/loom`, so the binary shows no builder's name), strips the binary, puts it into `loom.bundle`, signs that with the Developer ID of Tana IntelSoft SRL from the keychain and the hardened runtime, with `loom.entitlements` so that commands may still ask for other apps, calendars and contacts when launchd has started loom and not Terminal, and so that loom may use iCloud Keychain, has Apple notarize it with the login that `xcrun notarytool store-credentials loom` keeps in the keychain, puts that approval into the bundle (`stapler`), collects the licenses of every dependency and of what is in `Vendor` into `LICENSES.txt`, and assembles `dist/` — the website pages, `install.sh`, and `loom.tar.gz`. `publish.sh` runs it, rsyncs `dist/` to the website's server, compares the published files byte for byte and installs loom from there once. The website in `site/` is a plain HTML page with a `curl … | sh` install command; `@ADDRESS@`, `@SUM@`, `@SIZE@`, `@VERSION@` and `@DATE@` placeholders are substituted at release time.

`loom.bundle` is a folder like an app's, because iCloud Keychain is only for programs with a provisioning profile, and a single file can't carry one. Its name doesn't end in `.app`, so the Finder doesn't show an app that does nothing when it is opened. What people start is a link beside it to the program inside. The profile is `loom.provisionprofile`, of the type Developer ID, for the App ID `ro.tana.loom`, from the developer account at Apple. It has to include the certificate that signs loom. Otherwise macOS ends the program before it does anything, which `release.sh` notices. Such a profile is valid for 18 years, and after that this loom doesn't start any more. The sentences in `Info.plist` are for macOS to show when a command asks for other apps, calendars, reminders or contacts.

## What a request does, from beginning to end

**Terminal agent (`loom agent`)**

1. `Loom.swift` (`@main`) dispatches on the first argument. `Options.swift` merges `~/loom/config.json` with the command line (the command line wins) into an `Options` value, and resolves the model name to a folder under `~/loom/models` via `Models.swift` / `Place.swift`. Without a name it is the model that other looms have at work.
2. `Agent.swift` owns a `SharedEngine`, a `Judge`, a `Tools`, and a `Conversation`. It opens `Window.swift` (the terminal UI: raw mode, mouse, bracketed paste, a `Draft` input box, a `Keyboard` that decodes bytes into `Key`s) or reads stdin when piped.
3. `Conversation.swift` keeps the message list and an estimated token size (a guess: every digit counts as one token, every other character as half), builds a `Request`, and sends it to the engine as JSON.
4. The engine runs in a process of its own, `loom engine`, which all looms of the user share. `SharedEngine.swift` is how one loom sees it: it joins the process that runs or starts one, and hands on requests and replies. They go over a Unix socket, `~/Library/Caches/loom/engine.sock`, as lines of JSON (`Order.swift`). `EngineHost.swift` is the process: it counts the looms, carries out their orders, and ends 3 seconds after the last one has left.
5. `Engine.swift`, in that process, is an actor that owns the `LoadedModel`. It works on a private serial queue, because MLX blocks its thread while the GPU works. Requests that come at the same time take turns after each pass of the GPU, and the one that has had it for the shortest time goes on. It checks `Room.swift` for enough free memory first, sets `MLX_METAL_RESIDENCY_REFRESH_INTERVAL_MS=500`, and takes a `WiredFixedPolicy` ticket so macOS does not compress the model.
6. `LoadedModel.swift` tokenizes (breaking template marks like `<|im_end|>` with a divider character so a web page cannot end its own turn), feeds tokens through `MTP.swift` (speculative decoding: one pass can write up to eight tokens) or a plain `TokenIterator`, and streams the reply back as `ChatEvent`s. What an earlier request had the model read is found in `PromptCache.swift` or on disk, so only the new end of a prompt is read. `ReplyParser.swift` splits the stream into text, thoughts and tool calls; `Eyes.swift` substitutes picture tokens for vision models.
7. When the reply carries tool calls, `Tools.swift` carries them out — reading and writing files (keeping each file's own encoding), finding files and text in them through `Search.swift`, running `/bin/zsh` commands through `Shell.swift`, searching DuckDuckGo and reading pages through `Web.swift`/`WebPage.swift`, having the user choose between answers, and loading skills from `~/loom/skills/<name>/SKILL.md`. `Judge.swift` separately asks the model to classify whether a command is dangerous, which skill fits the request or whether an answer says nothing, using `leadOfYes` (how far "yes" is ahead in the logits) against thresholds.
8. The loop in `Agent.swift` (`carryThrough`) keeps calling `reply` and `carryOut` until nothing is left to do, saving the conversation, encrypted, in `~/loom/sessions` after every step. There is no limit on the steps: after a request that took more than three, the model is asked what is left, and goes on until it says that nothing is. When three quarters of the context are full, `Conversation.compact` puts a summary with fixed headings in the place of the messages, all but the last steps.
9. Work on many files goes through the tool `for_each`: `Worklist.swift` divides them into parts, and each part goes to a helper, a second `Conversation` with an empty memory on the same engine, one after the other.

**Server (`loom serve`)**

`Server.swift` listens on a TCP `NetworkListener` and serves the same OpenAI shape, with the same engine that the agents use. `HTTP.swift` turns socket bytes into an `HTTPRequest` (64 MB body limit, 64 KB head; it answers `Expect: 100-continue` early because curl otherwise waits a second). `API.swift` decodes `ChatRequest`, refusing options that would change the meaning of the reply (`n` other than 1, non-text `response_format`, `tool_choice` other than "auto"/"none"), and folds sampling options into `GenerateParameters`. Each request runs in a task group alongside a wait for the connection to close, so when the client hangs up, the answer is cancelled and the GPU stops. Streamed replies are server-sent events that end with `data: [DONE]`. `Dashboard.swift` shows what `serve` is doing while it runs.

**Downloading a model (`loom pull`)**

`Pull.swift` lists files through the Hugging Face API (only `.safetensors`, `.json`, `.jinja`), downloads in 32 MiB pieces with an `autoreleasepool`, checks the SHA-256 of each large file against the LFS metadata, and downloads `config.json` last on purpose, so a folder without it can't start half a model. `Models.swift` counts a model as ready only when its `config.json` exists.

## What it keeps on disk, and in which format

Everything lives under `~/loom`, or under the folder that the user gave to `loom init`, to which the link `~/.loom` leads (`Loom.link`). The variable `LOOM_HOME` goes before both, to use another one only for once (`Loom.folder`). The engine's socket, log and lock are always in `~/Library/Caches/loom`, because a disk in ExFAT can't have a socket, and `install.sh` puts the program itself in `~/loom/bin`, as `loom.bundle` and the link `loom` to the program in it. Otherwise loom makes nothing in `~/loom` when the user chose another folder. Before its work `Loom.checkFolder` stops with the first steps when nothing is set up, and says so when the disk isn't connected, so that nobody thinks everything is lost. The user reads the real place (`Loom.folderName`), and the model the one through the link (`Loom.folderPath`), also where a skill says `~/loom`. `loom where` prints the real place without a ~, so that other commands can take it, such as `open "$(loom where)"`.

- `config.json` — settings, read by `Options.swift` and turned into `--name value` arguments placed *before* the real ones, so the command line wins.
- `AGENTS.md` — who the agent is and how it should work, in the user's words, and what they want it to remember; created with default text if missing. loom's own rules are in `Agent.swift`.
- `skills/<name>/SKILL.md` — one kind of work the user keeps; the description is taken from the YAML at the head of the file. `loom reskill` puts back those that come with loom.
- `sessions/<code>.loom` — conversations, one encrypted file for each. In it are its name, which says when it began and what it is about, and as JSON the folder, the messages, the summaries, the size in tokens and the title, all keys in snake case (`Session.swift`); deleting moves to the Trash. The `.json` files of looms before 1.3.4 stay as they are, and `/resume` doesn't show them.
- `cache/conversations/<model name>/<UUID>.loom` — what a model has read, encrypted, with a `version` stamp and an `outline` of reusable prefixes, so a long prompt need not be read again (`SavedPrompts.swift`, `PromptCache.swift`).
- `cache/background/<group>.log` — output of background commands, encrypted, by their process group (`Shell.swift`).
- `cache/output/<time>.txt` — the whole output of a command that wrote more than the model gets, up to 10 MB of each, encrypted. After a week they are deleted, when the next one is written (`Shell.swift`). Pictures pasted into the window are here too, as `<time>.png` or `.tiff`, encrypted as well.
- `engine.sock`, `engine.log`, in `~/Library/Caches/loom` and not in this folder — where looms find the engine's process, and what that wrote last, which tells why it ended if it does so unexpectedly (`EngineHost.swift`).
- `cache/mlx.metallib` — the Metal kernel library written out of the running executable before MLX touches the GPU (`Kernels.swift`).
- `answers/` — helper answers, encrypted: one `.txt` per call of `for_each`, and one `.jsonl` per task with a line `{"part": "<ids of the pieces>", "lines": ["…"]}` for each part, so nothing is done twice (`Worklist.swift`).
- `scratchpad/` — what the agent makes for itself, such as scripts and lists; it writes there without asking (`Tools.swift`).
- `models/` — the downloaded model folders (safetensors, config, tokenizer, chat template), with the layer for guessing in `mtp/`.

The cache and the scratchpad can always be deleted: without the cache the model only has to read again.

An encrypted file (`Vault.swift`) begins with a line of text that says only loom can read it, and 8 bytes that name its key. After that come pieces, each with its length in 4 bytes, the highest first, and what AES-GCM makes of it with a key of 256 bits: 12 bytes of nonce, the data, 16 bytes of tag. The key itself is in the login keychain and, with the loom from the website, in iCloud Keychain, both under the service `ro.tana.loom`. `scratchpad/`, `AGENTS.md`, `config.json` and `skills/` stay as they are, because programs and the user work with them. An encrypted disk image for the scratchpad was tried on macOS 27: it opens in 0.6 seconds and closes in 0.5, but macOS takes it for a removable disk. So Terminal would need another permission, a scheduled task may never get it, and scripts that run while no loom is open would find nothing.

## Why it is made this way

The code is full of measured constants, and the comments say so. The agent's sampling is fixed (temperature 0.6, topP 1, topK 0, minP 0.1), because with the settings that Qwen4 comes with, every fourth reply in Romanian had Chinese words in it. After 10 steps without a file change a helper must answer and the agent is told to go on, because a 35B model looks at the same few things over and over. Without being told how full its memory is, it left the reading of a whole project to helpers in none of 4 tries. The size of new messages is a guess rather than the work of a tokenizer; after each reply the engine's exact count takes its place. Asked to do something, the 9B wrote down a command instead of running it in 15 of 35 tries, until the last lines of the rules said that a command is no answer (then 1 of 20). Whether the date and the folder come before the rules or after them makes no difference to either model, but after them a new conversation in another folder starts in a second or two, because all before them is already read. Asides are given the `tool` role so the model does not have to re-read what it did after a user message. The model itself judges commands, apart from the conversation, so that nothing said or read there can talk it into an answer. It stays in memory until the last loom ends, because macOS would otherwise compress it at every pause and the next step would have to wait.

The model has a process of its own so that looms can start and end in any order, and a crash of MLX doesn't take a window with it. Without the turns, a question in one loom waited for all of a long reply in another. They cost nothing that can be measured: both models read and write as fast as before, and two replies at a time are each half as fast. What is written in turns is the same, token for token, as one after the other.

## The files

Each section describes a file under `Sources/loom/`. Long ones were read in two parts.

### Loom.swift

The program's entry point and terminal plumbing. `Loom` is an `@main enum` that keeps every file it writes under `~/loom` (`folder`), and `main()` dispatches on the first argument to `agent`, `init`, `key`, `list`, `pull`, `reskill`, `serve`, `update` or `where`. Anything else has to be a folder, in which the agent then starts. Without an argument it shows the help, and the first steps if loom isn't set up yet, and `--version` shows `version`, which is raised by hand for each release. `engine` and `record` are only for loom itself: the first is the process that has the model (`EngineHost`), the other one keeps what a program in the background writes (`Shell.record`). `join(_:isForAgent:)` makes the options and the `SharedEngine` for an agent or a server. `text(of:orNew:)` creates a file in the folder with default text if it is missing, then returns its contents.

- Output goes to standard error only, through `log`, `showPanel` and `hidePanel`, which share a `Mutex`-guarded `panel` string; the panel is erased with `\u{1B}[J` and the cursor returns via `\u{1B}[<n>A`, so wrapping is switched off (`\u{1B}[?7l`) while it is drawn.
- Exit codes: `quick_exit(0)` after `agent` and `engine` (a plain exit would take MLX's locks away from a model still reading), `quick_exit(130)` on `CancellationError` or a second Ctrl-C, `quick_exit(1)` otherwise.
- `forgetTerminal()` points stdout/stderr at `/dev/null` once the terminal was closed, because writing to it would crash loom, which still has something to save. The window may write before that signal has come, so it goes through `Window.send`, which doesn't crash then.
- `describe` unwraps `LocalizedError.errorDescription`, falling back to `"\(error)"`.
- An extension of `URL` tells files from folders, wherever links lead (`exists`, `isFile`, `isFolder`), and lists a folder (`names`).
- `alone(in:)` holds a lock on a folder, so that two looms that start at the same moment don't both make a key.

### Session.swift

A conversation on disk, one encrypted file in `~/loom/sessions` for each. Its name, which says when it began and what it is about, is only in the file. The file itself is called by a code that `Vault` makes from the name, always the same one, so that a name still leads straight to its file. `Session` is a `Codable` struct holding `folder`, `messages`, `summaries`, `size` (tokens the model must keep in mind) and an optional `title`.

- `names()` lists the names newest first by the modification date of the files. It reads each only once, because a file never gets another name (`known`), and leaves out those that can't be opened. `closed()` tells how many need a key that this Mac doesn't have, and which can't be read, so that one bad file on a disk doesn't keep the user from the others. A damaged one goes by its code, so that the user can delete it. `load`/`save`/`delete`/`rename` take names, `delete` moving to the Trash so the user can get it back. It returns what the file is called there.
- `date(of:)` tells when a session was last saved, by whatever loom. When that isn't what the agent remembers, another loom goes on with the same conversation, and the agent saves its own under another name.
- `name(for:insteadOf:)` builds the file's name: when the session began, such as `2026-12-27 19.41.59` (the first 19 characters of the old name if there is one), then at most 60 characters of its title or of what the user wrote first.
- `text(in:)` is what the model reads: the name, a folder line, the summaries, then only the user's and assistant's messages, with tool calls rendered as `[step]` brackets and tool results dropped. `read_file`, `grep` and the helpers of `for_each` all take it, so their line numbers are the same.
- For the tools a conversation is a file `<name>.json` in `sessions`, as `listing(of:)` shows the folder, though there is none of that name on the disk. That way `glob` finds one by its date and `grep` by what was said, and the model reads it under the name that it saw. The real path works too.

### Engine.swift

`Engine` is an actor that owns the model, in the process of `EngineHost`. It runs MLX work on a private `DispatchSerialQueue`, because MLX blocks its thread while the GPU works. `Status` is what a loom shows of it: asleep, loading, idle, reading, writing (with tokens/s).

- **Turns.** Each request is a `Turn` with the time it has had the GPU. After every pass (512 tokens read while others wait, or up to eight written) it calls `pause`, and the request with the least time goes on. A new one begins with the least time of those at work, so it isn't given back what it didn't use before. `orders` counts what waits outside of the actor: only then does `pause` let others in with `Task.yield()`, because for a request alone that took 2 % of the 35B's speed.
- `change(to:)` checks `Room` first. Then new requests wait, those at work come to their end, the model is dropped, and up to 3 seconds pass until macOS has its memory back. The next request loads the new one. So there are never two in memory.
- `save(_:)` writes the conversation of one loom to disk, or all. It waits up to 3 seconds for a request of that loom which hasn't noticed yet that it was cancelled.
- It sets `MLX_METAL_RESIDENCY_REFRESH_INTERVAL_MS=500` and takes a `WiredFixedPolicy` ticket of the size of the model (`Room.size(of:)`) so macOS does not compress it at every pause. It takes the ticket before it loads the model: measured with the 35B on a Mac with 36 GB, macOS otherwise compressed up to 20 GB during the load and moved memory of other programs to disk.
- VLM or LLM factory is chosen by `Models.canSee`; an MTP drafter is loaded when `Models.hasMTP`. Before that, `MiniCPM5.register()` adds loom's own model to those that the LLM factory knows.
- `isLoaded` is already true while the model loads, so that a second loom which comes meanwhile isn't told that there is no room for it.
- MLX must not be asked for anything before `Kernels.install()`, not even to clear its cache: without its kernels it ends the process.

### EngineHost.swift

The process that has the model in memory, started as `loom engine <model> --context … --cache …`. `start(with:)` starts it from a loom, in a session of its own, so it goes on when the terminal closes. `run(with:)` is what the process does until nobody needs it any more: no loom has joined, nothing is left to be saved, and 3 seconds have passed since the last one left (10 after the start).

- **Only one.** The process holds a lock (`flock`) on the folder `~/Library/Caches/loom`, which goes with it however it ends. Another one that is started at the same time gives up as soon as the first one answers, or takes over if that is just ending.
- **The socket** is `~/Library/Caches/loom/engine.sock`, the same for looms with different folders. The user may delete it at any time, so twice a second the process looks whether the file is still there, and listens anew if it isn't. A file alone proves nothing, so `isListening` really connects.
- **Orders.** Each connection carries one order, and closing it cancels the work, like a request to the server. A loom that has joined keeps its connection open, which is how it is counted: also a killed one is gone at once.
- **Which model.** The first loom's. One that comes while others are there gets the model at work, whatever it was started with. After `change`, all that have joined are told.
- What the process writes goes to `~/Library/Caches/loom/engine.log`. `lastWords` is the last line of that, for the error that a loom shows when the engine ends unexpectedly.

### SharedEngine.swift

The engine as one loom sees it, with the functions that the conversation, the judge and the server need: `generate`, `readAhead`, `leadOfYes`, `save`, `change`. Requests are the JSON of a chat completion, so those that `loom serve` gets are handed on as they came.

- `init(for:)` joins the engine that runs, or starts one, and throws when there is no room for the model, so that whoever starts loom hears it at once. A crash of the engine ends its connections; the next request joins again and thereby starts another one, with the model that was at work.
- `status` is only about this loom's own requests. `model` is the one at work, and `host` the process that has it.
- `modelAtWork()` asks for the model of other looms before the options are read, so that no name is needed.
- An engine that ends in the middle of a request is a `Setback`, as is a GPU that fails. `Agent.persevere` tries again after one.

### Order.swift

What goes between a loom and the engine's process, each in a line of JSON. `Order` says what is wanted (`join`, `look`, `reply`, `readAhead`, `leadOfYes`, `save`, `change`) and what the options of the loom say; the request follows it, `length` bytes long. `Answer` is what comes back: the model, activities, events of a reply, a lead, and at last `done` or `failure`.

- `Order.version` has to be raised whenever orders or answers change, because an older loom may still be running. The engine then tells the newer one to close it first. Version 2 changed neither, but the engine of the first one writes to disk without encryption.
- `Problem` carries an error over and makes the same kind of error of it on the other side: a `Failure` with its HTTP status, a `Setback`, or a `CommandError`.
- `Lines` takes lines, and the bytes after them, from a connection.

### Server.swift

`Server` listens on a TCP `NetworkListener` and serves an OpenAI-shaped API: `GET /v1/models` and `POST /v1/chat/completions`, anything else a 404 `Failure`. Each request runs in a task group alongside a wait for the connection to close, so when the client hangs up, the answer is cancelled and the GPU stops.

- `beginActivity` with `.idleSystemSleepDisabled` keeps the Mac awake, unless `options.isPrivate`.
- Signals SIGINT, SIGTERM and (only when a terminal is attached) SIGHUP cancel the work, and loom saves what the model has read before it ends; a second Ctrl-C calls `quick_exit(130)` at once.
- `loom serve` uses the same engine as the agents. If they have another model in memory than the one it was started with, it serves that one and says so. `modelID` is always the one at work.
- For each request it logs the tokens, how many of them were cached, the time to the first token and the speed.
- Streaming sends deltas and, with `includeUsage`, a final usage chunk; a mid-stream error travels as an event rather than a status.
- Errors that are `ClientGone`, `CancellationError` or `NWError` count as disconnections and are not reported.

### Conversation.swift

Holds the running dialogue with the model: `Message` (a role, text, optional reasoning, tool calls, images, and flags for whether loom or the user wrote it), and the `@MainActor` class `Conversation`, which keeps the message list, its estimated token `size`, and the tools, and turns it into `Request` values sent to an `Engine`. Its work is `reply(mayCallTools:)` to stream one answer (printing it through `Terminal`), `compact(workingOn:)` to replace old messages with a summary, `ask(_:status:adjust:)` for a one-off question that leaves the conversation untouched, and `readAhead()` to warm the engine while the user types.

- **Token counting is a guess, not a tokenizer.** `size(of:)` counts every digit as one token and every other character as half, and adds `Eyes.tokenLimit` per image. Everything else — `room` (`limit * 3 / 4`), `fullness`, `canTakeResult` (`size < limit * 4 / 5`), `resultLimit` (the characters that a tool's result may have) — is derived from that estimate.
- **Limits and numbers.** `answerLimit` is 3072 tokens for `ask` answers; `replyLimit` defaults to 16 384; the summary prompt asks for at most 500 words; a request's own text is cut to `limit / 8`. Fixed sampling: temperature 0.6, topP 1, topK 0, minP 0.1.
- **Asides come back as tool messages.** `add(aside:)` prefixes the text with `asideStart` and gives it the `tool` role, because after a user message the model would otherwise have to read all it did again; `aside(in:)` strips the prefix back off.
- **Shortening.** `compact` asks for a summary in the format of `summaryFormat`, which is taken over from opencode: objective, requirements, decisions, state of the work, next move, files, facts. A reply without any of these headings is asked for once more, as the user. An earlier summary is brought up to date, so there is only ever one. The last steps stay word for word, as many as fit in `limit / 6` (`recentStart`), and so do the skills. The paths of what helpers answered are added, also those from before an earlier summary.
- **Instructions are a list of texts**, each a system message of its own. What never changes is in the first one, and the engine goes on from its end in every new conversation. `resume(_:)` also takes sessions of older versions, which have a single system message.
- **Is all done?** `whatIsLeft()` asks for only the word done when nothing is. An answer that begins with it as a sentence of its own counts too, because models go on and tell what they did.
- **What a command does.** `explanation()` asks about the call that was just made, while its result is still missing, and leaves the conversation as it is.
- **What the user writes next.** `guess()` has the model write one message as the user, which the box then offers. It leaves the conversation as it is too, and shows no status, because it runs while the user reads or writes. The question comes from a tool, or the model would have to read again all it did for the request, and its thought is cut after one token (`reasoningBudget`). Marks of a list and quotes are left out, of several lines only the first with at most 80 characters counts, and the word none means that nothing is likely.
- **Going on later.** `resume(_:)` restores a `Session` and, if the model had tool calls in flight, tells it that "Loom was closed before the result came".
- **Circling and cut replies are detected, not prevented.** `start(ofCircling:)` looks for a run of 20+ repeated whole sentences and returns the text before it, so the reply is discarded and a `problem` is returned instead. When a reply is cut by `.length`, its tool calls are dropped too. A reply that was a call but didn't begin like one, such as the 9B's `run_shell_command<parameter=command>…`, is lost as well, because the model would copy it.
- **A silent answer is retried.** If a thinking reply produces only whitespace and no calls, `reply` runs again with `isThinking: false`; `ask` likewise loops over `[isThinking, false]`.
- **On failure** (`Failure`), the last message is removed and its size subtracted, on the reasoning that if it didn't fit, nothing after it would either.

### Agent.swift, first part

The entry point for `loom agent`. The `@MainActor final class Agent` owns a `SharedEngine`, a `Judge`, a `Tools` and a `Conversation`, and drives the whole loop: `run()` either works on a request given on the command line or on stdin, or opens a `Window` and calls `converse()`, which reads lines and passes them to `answer(_:)`. `answer` dispatches the slash commands listed in `Self.commands` and otherwise calls `work(on:)`, which resets the `spent` tally, compacts if needed, and calls `carryThrough(_:in:)` — the loop that keeps calling `reply(in:mayCallTools:)` and `carryOut` until nothing is left to do, then prints seconds, steps and tokens/s.

- **State it keeps**: `options`, `folder`, `engine`, `judge`, `tools`, `conversation`, an optional `helper` (a second `Conversation` for a sub-task), `current` (the in-flight `Task`), and the queues `answered`/`unanswered` for what the user wrote while the model worked.
- **Limits, as numbers**: `refusalLimit = 3` refused look-ups before tools are withdrawn, `failureLimit = 5` useless replies before it throws, `looksLimit = 10` steps without a file change before a helper must answer, `muchReading = 0.33` of the context before the model is told to hand reading to `for_each`, `titleLimit = 24` characters, `attemptLimit = 10` retries when the GPU fails, `quickSteps = 3` before the model is asked whether anything is left. Before the first call for a request is carried out, unless that is a skill already, `learnSkill(insteadOf:)` has the judge pick one. If there is one, it takes the place of that reply, with a thought to go with it, so that the model begins with the instructions and doesn't see what it wanted to do. Of 10 requests for a skill the 9B now begins all with the right one, and on its own only 4. When the instructions came after the first step, it often had the answer already and still went through all of them.
- **Nothing is known for sure**: the rules tell the model that what it remembers is a guess, to be checked with a tool. Because small models don't always do that, `carryThrough` looks at an answer that came without a single tool. If `Judge.claims` finds something in it that could be wrong, the model gets `doubt` once and has to check it. When it still uses no tool, a red line says so. Of 21 answers about code and numbers that the 9B gave before, 5 were wrong. With this none of 20 was, and 2 more tries came to no answer. It takes about half as long again.
- **The second check**: an answer that came after a tool can still be wrong. After a search the 9B made up a modifier of SwiftUI, and after `sysctl` it told of cores that this Mac doesn't have. So at `high`, the effort that loom begins with, `contest` has a helper look for something wrong in the answer (`Tools.objection`). What it finds goes back to the model once, which looks into it and answers anew. The helper sees what was said since the request before, but not how the model came to its answer, and has at most `checkLimit = 6` steps. There is no check of what was done (`Judge.wantsChange`), because nobody can prove afterwards that a line wasn't there before: of 4 such answers helpers contested all, though 3 were right. Nor is there one when the user has already written what comes next, and a check that is at work ends after its step then. When helpers knew only the request and the answer, and loom took any verdict that didn't begin with yes for an objection, 9 of 13 objections were wrong. Now 3 of 18 checks found something, each time rightly, and one missed a mistake. A check takes 10 to 60 seconds, after a search also longer.
- **What the second check may do**: it works in a new folder in the scratchpad, which is deleted afterwards, and what it writes doesn't count for `/undo`. Without that the 9B left its test programs in the user's folder. It gets the web only if the answer came from there too, or from memory, so that less of the user's files gets into a search. That is no promise: the helper also sees what was said since the request before, which can have something from them, and the model itself can search for whatever it has read. In auto and in scripts it asks nobody: what needs a permission isn't done. In manual it asks as the model does, and when the user writes something else instead, that goes to the model and the check is over.
- **Effort**: `/effort` sets `Conversation.effort`, which is `high` at first. `low` allows 800 tokens of thought before each step and `high` 2,000, while `off` leaves it out. Qwen4 is also told the word, which stands at the beginning of its prompt, so after a change it reads the whole conversation again. Helpers stay at `low`, or `off`, with the budget of their `Errand`.
- **Guesses**: after an answer, but not after a command, a mistake, a stop or an answer in a single step (`hasWorked`), such as to a greeting, `prepare(for:)` has the model guess what the user may write next, and shows that in the box. Only then does it read ahead. In the other order the guess would throw away what was read, because models with recurrent layers can't go back in it. When the user sends something, the guess is stopped first, so nothing waits for it and none shows up late.
- **Title**: after the first step, or the first answer, `findSubject` has the judge find a title of at most 24 characters. It shows on the box and in the terminal's own title until `/rename` gives another one. `Session.title` keeps it, but the file is still named after the request.
- **Before the window opens**, `openVault()` gets the key, because the Keychain may ask the user, and deletes the plain copies that a killed loom has left (`Loan.endOld`). What the user has to know of stands in the window then: how many conversations come from another Mac, and which can't be read.
- **On disk**: `save(after:)` writes the conversation to `~/loom/sessions` as a `Session`, after each step of the work (`keep()`) and at its end, and only the main one, never a helper's. `conversation.save()` is something else: when loom is left, it keeps what the model has read in `~/loom/cache`.
- **Other looms**: `follow(to:)` takes over the model that another loom has changed to, and says so; `wanted` keeps it quiet about a change of its own. `saved` remembers under which name and when the conversation was saved. If the file was saved since, another loom goes on with the same conversation, and this one gets a new name instead of writing over it.
- **Surprises**: A bare `/resume` or `/delete` is answered with "There are no saved conversations yet", because the window opens its list of names instead of sending them as long as there are any. `resume(_:)` deliberately nils `sessionName` and `title` first, so a half-failed load can't be saved under the old name. `pipedText()` polls stdin for 2000 ms and warns, because a program that starts loom may leave the input open.
- **Why**: the comments say the numbers were measured — the 35B "looked at the same few things over and over", and without the reading warning it left the work to helpers in none of 4 tries.

### Agent.swift, second part

Private machinery of the agent that sits behind the public loop: `answerAsides` lets the user speak while helpers work and answers in a sentence or two without tools; `persevere` reruns a block after a `Setback`, when the GPU fails or the engine's process ends, with a pause of `min(10 << attempt, 300)` seconds; `carryOut` feeds tool results back into a `Conversation`, skipping calls once the user has written something new; `undo` reports what `tools.undo()` took back. The rest builds the prompt text: `instructions`, `helperInstructions`, `rules`, `character`, `machine`, `situation`, `computers`, `description` and `guide`.

- Prompts are assembled from `~/loom/AGENTS.md` (via `Loom.text(of:orNew:)`, falling back to `Install.character`) and, if present in the working folder, `CLAUDE.md`; the first existing of `AGENTS.md`/`CLAUDE.md` is quoted under "From …".
- `instructions` returns two texts: who the agent is, the Mac and the model it runs on, and the rules, about 4000 tokens with the tools, which are the same in every folder and on every day, and then the date, the folder, the user's other computers, the folder's guide and the names of the skills, mostly under 300. opencode has them in this order too. A loom in another folder, or after midnight, has only the second one to read.
- `reminder` names the skills once more at the very end, right before the request. What each is for stands in the description of the tool. Among the rules the same words had the 9B begin with the right skill in 1 of 10 tries, and at the end in 4.
- `rules` is short, as opencode's instructions are: what concerns only one tool stands in its description, in `ToolDefinitions.swift`.
- Folder listings are capped: `description` names at most 60 entries, then adds "and more". It says that what is hidden isn't among them, or the model would tell that there is no such file.
- `computers` names up to 20 from `~/.ssh/config`, each with whole commands for ssh and ping, because its address in the network is often not like its name for ssh, and the 9B copies commands more surely than it puts them together. The one for ping ends with an `echo`, so that it doesn't fail when the computer isn't there: a failed command is something to be mended for the 9B, and it went on until it had another computer's number. A server on the internet has only the one for ssh (`Computer.isNear`), so its number doesn't get into conversations. Told only that the file has some, the 9B took one of them for a word and searched the web for it. Helpers get them too, as they have the same `situation`.
- `tellDay` tells the model the date again when another day has begun, because a window can stay open for weeks.
- The rules say what to do when something isn't found: look on this Mac before the web, tell where one has looked, and believe the user about their own things. They also name the commands that only the user can type, from `Self.commands`, and `AGENTS.md` as the place for what is to be remembered.
- When the user asks something while helpers work, the model gets their last 10 lines, at most 300 characters of each, so that it doesn't make up what they found.
- `persevere` gives up on the loop after `Self.attemptLimit` attempts and then lets one final `work()` throw.
- `helperInstructions` has two variants: `means` when it may call tools, `alone` when it may not ("you are given all the text that you need … and have no tools").

### API.swift

The OpenAI-shaped surface loom serves: `ChatRequest` decodes a completion request and refuses, with HTTP 400, options that would change the meaning of the reply (`n` other than 1, a `response_format` that is not "text", a `tool_choice` other than "auto" or "none"). `parameters(defaults:)` folds the sent sampling options into `GenerateParameters`. Outgoing side: `ChatResponse` (with `Choice`, `Message`, `ToolCall`), `ChatEvent` for streaming, `Usage` and `ModelList`.

- `JSON` is the only codec: keys go both ways in snake case, and slashes are never escaped.
- `ChatResponse.ToolCall` ids are cut to 24 hex characters after a `call_` prefix, because "OpenAI caps ids at 40 characters".
- `Content` accepts a string or a list of parts, but only `data:image/…;base64,` URLs: "loom doesn't load anything from the web by itself", so a remote image URL is a 400.
- `Stop` likewise takes a string or a list; `mayCallTools` is true unless `tool_choice` is "none".
- A `repetition_penalty` of 1 is turned into `nil`: it has no effect, but any penalty keeps the MTP layer from guessing.

### Tools.swift, first part

The class `Tools` is what actually carries out a model's tool calls: it reads and writes files, finds files and text in them, asks the user to choose, runs shell commands, follows background jobs, loops over lists, searches the web, opens pages, and loads skills. Each call arrives as a `ChatResponse.ToolCall`, and `run(_:)` decodes its arguments into one of the nested `Decodable` structs (`FilePart`, `PicturePart`, `NewFile`, `Edit`, `FileSearch`, `TextSearch`, `Question`, `Command`, `Watch`, `Job`, `WebSearch`, `PagePart`, `SkillChoice`) and hands it to the private method for that tool. State is kept in three helper types: `Reading` (which files and command output the model has seen), `Looks` (whether a call returned nothing new), and `LookUps` (how much web use is left). `Errand` describes a piece of work handed to a helper, and `Change` records one file edit so it can be taken back.

- Every request pushes a new list onto `changes`, and `undo()` pops the last non-empty one, restoring each file's earlier bytes and skipping any file whose contents have changed since, printing a note instead.
- Limits, all hard-coded: `partSize` is `min(14_000, contextLimit / 4)` characters shown at once; for `read_file` it is 2,000 lines and `pageSize`, `min(50_000, contextLimit * 3 / 4)` characters, but never more than `room`, which `Agent.carryOut` sets to what the conversation still has room for; `glob` and `grep` return at most 100 lines (`mostResults`); `linesInMind` is `contextLimit / 2000 * 100`; the `Shell` gets `partSize / 2`; `Looks.limit` is 5 (a repeat counts as no news); `LookUps` allows 3 quick lookups, 20 for a thorough request, and 3 failures in a row.
- A command defaults to a 120 s timeout, and `monitor` to 3600 s without an `until` or 600 s with one.
- Surprises worth knowing before you change anything:
  - `read` and `write` keep a file's own encoding, and tell the model so when a file isn't UTF-8; an edit that the file's encoding can't represent is refused with a hint to use `iconv`, while a file that is rewritten whole is then saved in UTF-8.
  - `checkIsKnown` blocks a full rewrite unless the model has read the whole file, or the text came from a command's output, so what the user has just written isn't lost.
  - Approval is asked for a file outside the folder and `/tmp`, for a rewrite that `dropsMost` of the old text, and for any change at all in manual (`Terminal.isManual`), as a window begins, but never for one in `scratchpad`, the model's own place. A new file that the model would put into the user's folder although they only ask something goes there too (`isOnlyForItself`). Told so in the rules, the 9B still wrote each of its test programs into the user's folder. Each such file has the same path in a new folder there, `try-1` and so on (`Trial`), so that the parts of a small package stay together, and `withTrial` puts the real place into the commands that name it. So does a file that a command makes out of its own text with `cat` and `<<` (`beginTrial`), unless its path has a variable, as only the shell knows where that leads. A command that names one of them starts in the user's folder all the same, because a script may count or read what is there without naming any of it. When commands still started beside the script, one said that a project had 0 Swift files, without any error. Only a compiler starts in the folder of the trial, so that what it makes lands there, unless the command or the program names something in the user's folder (`start(of:runAs:)`). Then the model is told where it ran. The trial ends as soon as the user writes something more, because the next file may be for them. A single word, or up to three after the model has asked something, such as yes, isn't judged at all, as it doesn't tell what it is about: then a file goes where the model says. The helper who checks an answer has none of these files. `/undo` leaves them out. For the judge of commands the scratchpad is the same as `/tmp`.
  - `save` and `undo` leave a file encrypted that was so, such as one in `answers` (`Vault.rewrite`).
  - `edit` finds its place with `Passage`, also when the model wrote other quotes, dashes or spaces. If it finds none, the error shows the closest lines, so that the file needn't be read again.
  - `ask` has the user choose in the window (the tool `ask_user`). The tool is only there when somebody can answer (`canAsk`), so neither for helpers nor with `-p`.
  - `isInside` goes by the real path, so symlinks are resolved first.
  - When `looks.isTooMuch` fires, the result is replaced by a "kept back" message and `reading` is restored to what it was before the call.
  - Errors that mean the user refused or stopped the work (`Refusal`, `NobodyToAsk`, `CancellationError`) are rethrown; everything else becomes `Error: …` in the tool result.

### Tools.swift, second part

The tail of the `Tools` type: the user-facing layer over the agent's work. It shows progress (`atWork`, `show`, `Terminal.step`/`result`), asks the user to approve commands and risky URLs (`check`, `question`, `approve`), splits long tasks into parts handled by helpers (`forEach`, `answers(to:)`, `send`), verifies those answers (`thoroughAnswer`, `ranked`), and reaches the web (`lookUp`, `search`, `open`). A `String` extension at the end adds `lines` (splits on `\n`, drops a trailing `\r`) and a `fileprivate` `withLines(as:)` that re-ends text to match a file's line endings.

- Of a command's output the user sees the last 3 lines, and all of it after a click (`Line.output`). The model gets all of it, with lines over 1000 characters cut.
- Before the user decides about a command, `explain` has the model tell them in their language what it does and what it changes. It is told to say nothing about whether that can be taken back, because the 9B said of an `rm` that the Trash would have it. All of this is only its own word, so the command stands above it, the judge doesn't hear it, and loom's own question comes after it in another color. It costs one more short reply of the model, and without it the question comes all the same.
- When a command needs a permission and nobody is there to give it, the work ends (`NobodyToAsk`). But not when the user has only asked something (`Judge.wantsChange`): then `checkMayAsk` has the model look in another way. A command that runs more changed script text than `partSize` always asks, because that is too much for the judge.
- `scripts(in:)` reads only the first 500 bytes of a non-source file, and only the changed lines of a file over 4000 bytes.
- A command with `sudo` doesn't run when `sudo -n true` tells that a password is needed (`needsAdministrator`), because nobody can type it. In `sudo du … 2>/dev/null | tail` the error was hidden and the exit status that of `tail`, so it looked done. For the same reason a command without output says so when its errors went to /dev/null.
- `programs(in:)` also gives the judge the first 4000 bytes of each script that a command runs and that the agent hasn't changed. Without that, `zsh reset.sh` with an `rm -rf data` in it ran unasked. It finds a script after a shell or an interpreter, or in the place of a program, and follows `cd`. What `make`, `npm run` and variables lead to stays unseen.
- Helper requests are capped at 16,384 tokens, and non-tool helpers are told to answer in at most 400 words.
- `things(in:)` takes file names in any form, or runs `list` as a command. When that prints more than 10 things and most are no files, it asks the model once per list (`doubtedLists`) whether it means them.
- `ranked` has helpers compare answers in groups of 20 and pick 5 of each until 5 are left. Those come first, and all the others after them.
- `lookUp` counts the searches and pages that brought something and the failures in a row, and refuses repeats; a page the user named is free. Without internet, or after 3 failures in a row with nothing found (`areInVain`), `run` adds `LookUps.advice` to the error, so that the model says what it couldn't look up and doesn't make it up, and tells the user that the answer is from memory.
- `hasRoomForData` treats a site as carrying data if it has a `?`, is over 120 characters, or has a segment of 40 or more.
- `url(for:)` rewrites plain spaces before AM/PM into a narrow no-break space, because macOS names screenshots that way.
- `send` saves and restores `lookUps`, `reading` and `looks`, so a helper's reading doesn't count for others.

### Computer.swift

A computer that the user reaches with ssh: its `name` in `~/.ssh/config` and its `address`, which is the name itself if there is no `HostName`, and nil when it is reached over a port of this Mac, as through a tunnel. `Computer.all()` takes the file apart at each `Host`. Patterns such as `*` are no names. `Agent` tells the model about them, and `Judge` knows by them which commands go to a computer of the user's.

### DefaultSkills.swift

The skills that come with loom, as an extension of `Install`: `skills` has the path and the text of each of their files. To change what new users get means to edit this file, and `loom reskill` brings it to those who have loom already. There are fifteen: `calendar`, `copy`, `document`, `fix`, `mac`, `measure`, `media`, `network`, `replace`, `research`, `review`, `routes`, `space`, `table` and `tidy`.

- Each `SKILL.md` is short steps with whole commands, because a small model copies those and makes up options otherwise. `~/loom/` in it becomes the real folder when the model gets it (`Tools.learn`), but not in the other files.
- `find.md`, `check.md` and `part.md` are tasks for the helpers of `for_each`. What they find was measured with these very words. `readme.md` is for the model itself, when a README is wanted and not a documentation.
- The programs beside them: those in JavaScript are run by `osascript`, `devices`, `places`, `time` and `ask` by `zsh`, so they need no developer tools, and only `measure.swift` does. They run by themselves and have no ending in their names, because with one the 9B takes `node` for them. `places`, `devices`, `crash` and `ask` only look, and `pdf` and `excel` never write over a file.
- `places` measures the whole disk in about 5 seconds on an M3 Pro, with up to 16 `du` at once. What stands by itself in its list is taken out of the folder around it, so the numbers can be added up, and what is missing from the used space is told too. With a folder it tells what is in there. Before that it knew only some folders of the user's, and asked about System Data, MiniCPM5 went on with `du` and `sudo` for 5 minutes, without looking at the half of the disk outside of the home folder.
- `excel` reads and writes `.xlsx` itself, as a zip of XML, because macOS has nothing for that. A formula without a saved result stays empty and is counted, as it would be 0 otherwise.
- `ask` answers a question in SQL about Excel and CSV files. It copies them into a database of its own, and asks that in the safe mode of `sqlite3`, read-only, so that no question can reach another file or run a program. With `sqlite3` itself, the judge stopped harmless questions, and the 9B left out what tells the numbers from the text.
- `tidy` moves files only by a plan in a file, never over another one, and not what belongs to macOS or to programs. It writes down what it is about to do before it begins, so that `undo` works even if it was stopped.
- `calendar` goes through EventKit. The first use has macOS ask the user, for Terminal. It is the same for each app that `mac` controls.
- `mac` and `network` have more than one sheet: `SKILL.md` says which one is for what, and `settings.md`, `scripts.md` and `why.md` are only read when needed. With the steps for finding out why a computer can't be reached in it, the 9B went through all of them when it was only asked whether that computer is there. `mac` does common things in apps, so that the model writes no script for them, and it never sends a mail, but only opens it. `dictionary` reads from an app's own description what it can be told, without opening it, and without `sdef`, which only comes with the developer tools. `schedule` makes files of launchd in `~/Library/LaunchAgents`, all with a name that begins with `loom.`.
- What surprises in JavaScript for `osascript`: whole numbers of 64 bits arrive as text, so `=== 0` never holds. Its own dates don't arrive as an `NSDate`, and its own numbers arrive as 22.0, which launchd doesn't take.
- Texts with a backslash in them are raw strings, where a line goes on after `\#`.

### ChatTokenizer.swift

Wraps a Hugging Face tokenizer so MLX can use it. `ChatTokenizerLoader` loads the upstream tokenizer and rewrites its `chat_template.jinja`; `ChatTokenizer` forwards `encode`, `decode`, `convertTokenToId`, `convertIdToToken` and `applyChatTemplate` to it.

- Without a template file it falls back to the upstream one.
- The patch adds `or not (enable_thinking or reasoning_content)` to the template's `loop.index0 > ns.last_query_index` test, so an empty think block can stay instead of being stripped; the comment says old thoughts left in make replies repeat themselves.
- `applyChatTemplate` always passes `addGenerationPrompt: true` and never truncates.

### HTTP.swift

The HTTP of loom's own server: it turns bytes from a socket into an `HTTPRequest` and answers it, one request per connection. `HTTPRequest.init(head:)` reads the request line and headers, honouring `Content-Length` (and refusing `Transfer-Encoding` with 411), while `readRequest()` on `NetworkConnection<TCP>` keeps reading until the blank line, then the body, and returns the whole thing. Writing is done by `respond(status:with:)`, which JSON-encodes an `Encodable`, and by the event-stream trio `openEventStream()`, `sendEvent(_:)` and `closeEventStream()` (which ends with `data: [DONE]`).

- Limits: request body 64 MB (`largestBody`), request head 64 KB before 431.
- A surprise: when the client sends `Expect: 100-continue`, the server answers with `HTTP/1.1 100 Continue` early, because without it curl waits a second before sending a picture.
- `makeHead` always says `Connection: close` and labels any status other than 200 as "Error".

### Web.swift

Fetches and distils web pages with no account. `Web.search(_:for:known:size:)` queries the DuckDuckGo HTML endpoint, collects `result__a` links, unwraps the `uddg` redirect to the real address, appends each `result__snippet`, then reads the first few unseen pages in parallel and returns their text, the addresses and which pages fit whole. `read(_:)` handles one address directly, using PDFKit for `application/pdf` and plain decoding for text, JSON, XML, JavaScript and YAML.

- Limits: 10 MB per page (`sizeLimit`), 8 results, 3 pages read at once, a 60 s session for the main fetch and a 4 s `quickSession` for search results, which "soon goes on without the slow ones".
- `part(of:with:size:)` is the ranking trick: it keeps the opening third of a page plus the run of lines with the most query words, scored by inverse document frequency (`1 / log2(1 + count)`), on the claim that 40 of 44 answers land in there.
- The `String.words` extension splits on non-letters, and for scripts without spaces treats every two adjacent characters as one word, so Chinese matches on bigrams.

### WebPage.swift

Wraps a page in libxml2 (`htmlReadMemory`, the parser that comes with macOS) to get its text and links. `nodes(_:in:)` walks the tree, `write(_:to:asIs:)` flattens it, skipping the tags in `skipped` (nav, script, style, form, and so on) and breaking lines on the tags in `blocks`.

- `text` prefers a `<main>` or `<article>` longer than 500 characters and falls back to the whole root, prefixed by the `<title>`.
- `<li>` becomes `- `, `<td>`/`<th>` add two spaces, and inside `<pre>` whitespace is kept as written.
- Encoding matters: without a declared one the parser would take the text for Latin-1, so UTF-8 is sniffed from the bytes.

### Models.swift

Everything about the models in `~/loom/models`, seen through `Foundation` and `MLXLMCommon`. `Models.folder(for:)` resolves a name, a partial name or a path (delegating to `Place.folder` when it contains a `/`), and `find` insists on exactly one match, listing the rest on failure.

- A model counts as ready only when its `config.json` exists, because `loom pull` saves that file last, so a folder without it is unfinished.
- `list()` pads names to the widest one and adds its size on disk, plus "with MTP" or "sees pictures".
- `canSee(_:)` reads `modelType` and `visionConfig` from the config and also requires `preprocessor_config.json`, since text-only cuts of a model come without it.

### Place.swift

Turns the text a user types into a `URL`: either a local path (tilde expanded, standardised) or an `smb://server/share/folder` network share. For a share, `mounted(_:)` looks through `FileManager`'s mounted volumes for one whose remounting address matches, and `mount(_:)` calls `NetFSMountURLSync` to connect it the way the Finder does, so macOS can ask for the password and keep it in the keychain.

- The first path component after the host is taken as the share, and the rest is appended below it.
- A disk that can't tell its address isn't the one, so a failed lookup simply means "not mounted yet".
- Failure to mount reports `strerror` for a positive status, or the raw number.

### MTP.swift

Speculative decoding through the model's multi-token-prediction layer, so one pass can write up to eight tokens. `MTP` wraps a `StatefulMTPDrafterModel` plus the model, and slices the output head down to the first 131,072 vocabulary entries (`guessable`) — the comment's reason: the rest would make a guess take half as long again for tokens rarely guessed right. `MTPHistory` tracks what the layer has read (the model's state before each token, so `n` tokens read means `n - 1`), and `MTPIterator` drives the passes: it feeds pending tokens plus guesses, samples, counts how many guesses were right, and either advances or rewinds the caches.

- `repository(for:)` maps a model name prefix to an `mlx-community/<name>-MTP-4bit` repo; the list of names is hard-coded.
- `MTPIterator.passLimit` is 8; `pass()` clears the MLX memory cache every 128 passes.
- Surprise: when the layer leaves no hidden state to build on (Qwen4, per the comments), only one guess per pass is made, and with a `processor` in play no guesses at all are made, because penalties depend on the token before.
- A conversation that was cut without a checkpoint doesn't know the model's state before its next token. The state after it stands in, because the layer's cache has to stay as long as the model's.
- `GuessSampler` takes the likeliest token and keeps its softmax maximum as `chance`, used to decide whether a lone guess is worth appending.

### MiniCPM5.swift

The model behind `model_type` `minicpm5_moe`, MiniCPM5-15B-A2.5B, for the LLM factory of mlx-swift-lm, which doesn't know it yet. It follows the one in Hugging Face's transformers and can go once the library has its own. 28 layers, the first with a plain MLP and the others with 160 experts, of which each token gets 16 and one more that works on all.

- **Gates.** `q_proj` is twice as wide as usual: right after the query of a head comes its gate, which is multiplied with what the head finds.
- **`Router`** calculates in float32, as the original does. The corrections of a layer lie between 168 and 279 and differ by 0.5 at most, so in bfloat16 only one or two different ones would be left.
- **Number types.** The file from OpenBMB has the scales in float32 and all else in bfloat16. `Linear.result(for:)` brings each result back to the type of its input, or the caches would be in float32 as well.
- **Other conversions.** Files made by mlx-vlm have `language_model.` before each name, which `prepareCheckpoint` takes off, also from the settings of single layers. Newer versions of transformers write `rope_theta` into `rope_parameters`.
- **Checked against mlx-vlm.** With everything in float32, no score differs by more than 0.006 on texts of up to 3,000 tokens. Only after a token for which two experts are equally good, and either may get the last place, some do. It also reads and writes as fast: about 580 and 50 tokens/s with 8,000 tokens on an M3 Pro in low power mode. For a pass of 2,048 tokens it needs 2.3 GB on top of the weights and the conversation.
- The model has no MTP layer and sees no pictures. Its chat template keeps all earlier thoughts in the conversation.

### PromptCache.swift

Keeps conversations the model has already read so a request pays only for what is new. `PromptCache` holds the `CachedPrompt`s of all looms in memory, chooses the longest cached beginning of a token list, and falls back to `SavedPrompts` on disk; `CachedPrompt` owns the layers, the optional `MTPHistory`, checkpoints, and replies keyed by the first tool call's id. An `Outline` describes what is reusable, and `branch(at:)` makes a new conversation sharing a prefix.

- **Room.** `makeRoom()` lets go of those used longest ago when all together take more than `Room.forConversations` allows. What more will come after goes to disk first, from where it is back in a moment; of those that nothing goes to disk of, such as helpers' (`isKept` false), only the last three stay. A full conversation takes about 1.2 GB with the 35B and 1.8 GB with the 9B.
- **In use.** While a request is at work on a conversation (`isInUse`), another one that begins alike gets a copy (`branch`), and it is neither saved nor let go.
- On disk via `SavedPrompts`: tokens, `questionEnd`, checkpoint lengths, and replies. `save(_:)` writes the conversation that the given tokens go on with, or all.
- **Points to return to.** `saveCheckpoint` copies the layers that can't be cut. Kept are those at `starts`, where new conversations part from this one (after the first system message and after all of them), the last question, the end, and one more: of the others the one that leaves the smallest gap is dropped. On disk the second start is only worth its place if at least 1024 tokens lie between the two, such as a long guide of a folder.
- Extensions on `KVCache` say whether a layer `canBeCut`, its `length` and `size`, and how to `cut(by:)` — a copy, so the original doesn't hold the memory of what was cut.

### Diff.swift

`Diff.lines(from:to:in:)` turns two texts into marked lines for display, colored by the ending of the file and with a green or red background from edge to edge, using `String.difference` and then keeping only changed lines plus 2 lines of context, capped at 40 shown lines, with a "… N more lines" tail. If the two texts differ by more than 3000 lines, it skips the comparison entirely and marks everything removed and inserted, since comparing takes memory that grows with the square of the difference.

### LoadedModel.swift

The whole of the model's side of a conversation: `LoadedModel` holds a `ModelContext`, an optional `MTP` (multi-token prediction), an optional `Eyes` for pictures, and a `PromptCache` of `CachedPrompt` state, and it turns a `ChatRequest` into tokens, feeds them to the model, and streams the reply back as `ChatEvent`s. Its public surface is `generate`, `readAhead` (reads the conversation up to the last message so the next call is warm), `leadOfYes`, `save`, and `attempt`, which catches an `MLXError` and drops the caches, since what the model had read may be broken. Generation is done either by a plain `TokenIterator` or an `MTPHistory`-backed `MTPIterator`, chosen in the private `iterator(after:in:parameters:limit:stopTokens:forbidden:)`, and reading is done by `read` in passes so that a cancelled request keeps what it has read.

- **Turns.** Several requests may be at work, but only one at a time. Each calls `pause` after every pass, where the engine may let another one go on. In the middle of a pass it must not, because the layers are then ahead of `cached.tokens`. Errors of the GPU are caught by `withError` around each pass, not around the whole request.

- **Numbers that matter.** `readStep` is 2048 tokens per GPU pass, and `sharedStep` 512 while others wait (3 to 6 % slower); `sampling` is `GenerateParameters(minP: 0.05)`; `leadOfYes` reads only the last 256 tokens in its final pass, because the scores take half a megabyte for each token; a negative `maxTokens`/`maxCompletionTokens` means "no limit", so the limit becomes the room left in the context, whose size the loom that asks says in `contextLimit`.
- **Token handling.** before the chat template is applied, `quoted(_:isReply:)` breaks any mark in the texts, such as `<|im_end|>`, with the `divider` character `\u{10FFFD}`, so a web page cannot end its own turn and go on as the user; `tokenize` takes the divider out of the tokens again, so the model still sees the mark, as plain text. Two dividers in a row stand between the system messages, which the templates want as one. That way `tokenize` also finds where the first one ends (`firstEnd`).
- **Surprises.** `turnTokens` is built from the stop tokens plus the template's opening token; a request is read up to each place where a later prompt may part from it, and a checkpoint is made there: the `starts` of new conversations (`firstEnd` and `systemEnd`) and the last one or two turns (`replyStarts`); `presenceContextSize`/`frequencyContextSize` are set to the whole limit, because OpenAI counts the whole reply where the library counts only its last 20 tokens; a tool call already in `PromptCache` is re-sent as plain text rather than re-rendered, so the model need not read it again. `callToken`, which the model may not write with tool_choice "none", is the mark of a call up to its first space, because in MiniCPM5 (`<function name="`) only that part is a token.
- `attempt` also clears `preambles`, the map of already-read system turns used by `leadOfYes`.

### Skill.swift

`Skill` is one kind of work the user keeps in `~/loom/skills/<name>/SKILL.md`: a `name`, a `purpose` taken from the YAML `description` at the head of the file, and the `file` URL. `Skill.all()` lists the folder, sorted, skipping any entry without a `SKILL.md`, and collapses the description to one line. `call()` renders the skill as a `ChatResponse.ToolCall` for a function named `skill` with a JSON argument `{"name": …}` and a fixed id `call_skill_<name>`.

- The description regex accepts a YAML block scalar (`>`/`|`, with `+`/`-`) and follows indented continuation lines; anything unmatched becomes an empty purpose.
- A folder with no `SKILL.md` is skipped silently, and a missing `skills` folder simply yields no skills.

### Options.swift

Turns the command line and `~/loom/config.json` into one `Options` value: the model `URL`, host, port, context limit, cache size, thinking, force and the agent's `-p` request. `UsageError` carries a message; `Options.init(arguments:isForAgent:)` first reads the settings file through `Loom.text(of:orNew:)`, turns it into `--name value` arguments, and puts them *before* the real ones, so "the command line comes after the file, and so wins".

- `Self.arguments(from:)` decodes the file as `[String: JSONValue]`; a bool only yields an argument when true, a number or string becomes two arguments.
- A `DecodingError` whose `dataCorrupted` context has an `NSDebugDescriptionErrorKey` is reported with that text; otherwise with `it has to look like {"context": 65536}`.
- `init` re-throws a `UsageError` as `CommandError` prefixed with the file name, but only while `remaining.count >= arguments.count` — that is, when nothing was consumed from the command line, so the trouble must be in the file.
- Limits: `count` accepts only an `Int` greater than 0, and `"0"` for `--cache` is special-cased to 0, so a cache of none is expressible.
- `isPrivate` is just `host == "127.0.0.1"`.
- The model is resolved last: `modelAtWork`, the one of other looms, if there is no name, otherwise `Models.folder(for: name)`.

### Install.swift

`loom init [folder]` makes the folder where loom keeps everything, writes settings and skills into it, and changes nothing that is already there. With a path, `choose` has the link `~/.loom` lead to a folder named `loom` there, or to the path itself if it is named so or has the things of loom already. Without one it stays with the folder in use. The link takes the place of a setting, and its own path has no spaces, which the names of disks often have and models forget to quote. Nothing is moved. `Install.run` builds a list of `(path, text)` pairs — `config.json` from `Options.settings`, `AGENTS.md` from `character`, and every entry of `skills` in `DefaultSkills.swift` — reduces each path to its first two components to name the thing on disk, and skips any of those folders that already exists.

- It then prints where that is, two lists, "new there, and yours to change" and "already there, and left as it was", and what to type next: `loom pull` without a model, otherwise `loom agent`.
- `Loom.folder` is found only once, so `choose` has to come before anything that asks for it.
- `character` is what `AGENTS.md` says until the user changes it.
- What is in `~/loom` already stays as it is, also after an update.
- `loom reskill` is `Install.reskill`. It puts back the skills of this loom, each with all of its folder. One that isn't as it came, because it was changed or is the user's own of the same name, goes to the Trash first. Other skills aren't touched, and those that are the same stay where they are.
- `loom update` is `Install.update`. A loom that isn't in `~/loom/bin`, such as one built from the source, only says so, because the script would put a second one beside it. Otherwise the process goes on as `sh` with the website's `install.sh`, which puts the latest loom in `~/loom/bin`, also if it is there already. The script only takes one that is whole, signed by the team of Tana IntelSoft and starts on this Mac; until then the old one stays. The script itself comes from the website, so this doesn't protect from somebody who controls that.

### Dashboard.swift

What `loom serve` shows while it runs. `Dashboard.run` loops while the task is not cancelled, printing `rows` padded to ten characters, and sleeps 250 milliseconds between panels; the comment says only cancellation cuts the sleep short.

- `rows` pairs a label with a value: Model (with ", with MTP" when `Models.hasMTP`), IP, Port, URL, Open to, Context, Cache, Memory, Requests and Now, read from `engine.status` under a lock.
- `addresses` returns the host as it is, unless it is `0.0.0.0`, in which case `networkAddresses()` lists this Mac's IPv4 addresses over interfaces whose name starts with `en`, dropping `169.254.` link-local ones.
- `memoryInUse()` asks `proc_pid_rusage` for the `ri_phys_footprint` of the engine's process, as Activity Monitor shows it.
- Requests counts those of this server: all, and those at work.

### Pull.swift

Downloads a model from Hugging Face into a local folder, and can be run again to continue from what is already on disk. `Pull.init(arguments:)` turns the first argument into a repository (prefixing `mlx-community/` when no `/` is given) and the second into the folder and the name `loom serve` will use. `run()` builds one or two `Part`s — the MTP folder first when `MTP.repository(for:)` matches — then downloads each file through the private `download(_:of:progress:)`, which writes small files whole and resumes large ones byte for byte.

- URLs come from `https://huggingface.co`, listing files via `api/models/<repo>?blobs=true`; only top-level files whose name ends in `.safetensors`, `.json` or `.jinja` are taken, and of an MTP part only `config.json` and the `.safetensors` files.
- Pieces are 32 MiB (`pieceSize`), read through an `autoreleasepool` so a whole file never piles up in memory.
- A file is only accepted when its SHA-256 matches the LFS `sha256`; a mismatch deletes it and tells you to run the same command again. Files without LFS metadata are refetched every time, since they are cheap.
- `bytesOnDisk(of:)`, where the progress bar starts, counts only LFS files, because the small ones are fetched again.
- `config.json` is deliberately downloaded last, so a folder without it can't start half a model.
- The session is `.ephemeral` on purpose: a shared session would leave a cache in `~/Library`.
- Status 401/403/404 is reported as "Hugging Face has no public model".

### Shell.swift

An `actor` that runs the agent's commands one at a time. `run(_:in:timeout:limit:mayGoOn:)` starts `/bin/zsh` in the folder that it is given, with `noequals` and `nonomatch`, polls its output, and keeps `limit` bytes from its beginning and as many from its end. When that isn't all, the whole output goes to an encrypted file in `~/loom/cache/output`, and the note between the two ends says which. A command that names such a file gets a plain copy (`Loan`), and `Result.isIncomplete` tells when it named one in a way for which there is none. `follow(_:until:timeout:)` reads what a background command has written since the last time.

- Leftovers are tracked by process group in `leftovers: [pid_t: Leftover]`; `running()` lists them.
- What goes on in the background writes through another process, `loom record`, which encrypts it into `~/loom/cache/background/<group>.log`, because a program fails when nobody reads its output any more, also after loom has ended. It gets the key through a pipe of its own, so it never needs the Keychain. Logs of programs that have ended go away after a day, because another loom may still want to read them.
- `spawn(_:in:input:output:)` starts a program in a session of its own. The engine's process is started with it too.
- `plain(_:)` strips colours, links and repeated line states before anything reaches the model.
- `patience` (a `Mutex<Duration?>`) is nil while the user isn't waiting for the model, so nothing is cut short then.
- Waiting blocks a thread, so the actor uses its own `DispatchSerialQueue` rather than Swift's shared pool.

### Vault.swift

Encrypts what loom keeps of the user's conversations: `sessions`, `answers`, and `cache` with its `conversations`, `output` and `background`. A `Vault` is a key and what can be done with it. The key is a text of 28 signs, 140 bits, of which none looks like another one, so that the user can write it down. HKDF makes a key of its own from it for each `Kind`, and the id that names it in files and in the Keychain. The word in there is no secret, as this code is public.

- **Which key.** `lasting` is for what has to be read another day. It has the key of the latest conversation in the folder, so a folder that goes from Mac to Mac keeps its own. A folder without conversations gets the key that has been in iCloud Keychain for longest, or else in the login keychain, and loom only makes a new one if there is none. So most users have one key for ever, on all their Macs. If the Keychain doesn't have the key, no window opens: loom would otherwise go on with another key, and each Mac could read only its own part. `named(_:)` finds the one for a file, which may be another one.
- **Two keychains** have each key, if they take it (`store`). iCloud Keychain comes first (`named`). It brings the key to the user's other Macs, gives it only to programs with the access group in `loom.entitlements`, and never asks the user anything. But it needs a provisioning profile, so a loom that was built from the source can't use it, and Apple says that it only works where the user is logged in. That is why the login keychain has the key too. It gives an item to the program that made it, and to later versions with the same signature. For a loom that isn't signed, every build is another program, and macOS asks the user each time. A key that came from another Mac gets into the login keychain when a window opens. A script doesn't do that, because a locked keychain makes macOS ask for a password. Only a deprecated function keeps these questions from coming. So where nobody may be there to answer, in a script and in the engine, the Keychain gets 5 seconds (`patiently`), and only a window or `loom key` waits as long as it takes (`isAttended`). Without the key, such as over ssh, where the login keychain is locked at first, no window opens, but a script still works: `current` is then a key that only this loom knows, what commands and helpers write goes into a temporary folder that ends with loom (`place`), and nothing that a model has read is kept.
- **What the user sees of it.** On their own Mac nothing, because they don't have to do anything for it. A message only comes when something doesn't open: a conversation from another Mac, a Keychain that refuses, or a file that can't be read. It says what to do, and not that anything is encrypted. The model knows it, but is told to say so only when asked. With iCloud Keychain the key comes along to the next Mac. Without it nobody is warned: who keeps the folder on another disk and loses the Mac without having seen `loom key` once can't open those conversations any more. The help page says so under Privacy.
- **`loom key`** (`run`) is for Macs without iCloud Keychain and for a loom that was built from the source. It shows the key after Touch ID or the password, because any program could start loom for that. If the folder needs a key that this Mac doesn't have, it asks for it instead, and shows that of the other conversations if the user only presses enter. The id tells whether it is the right one. The key is never an argument, as shells write those down.
- **Files.** `head` and `seal` make a file. `Writer` adds pieces as they come, and `Reader` returns them one by one, also while the file still grows, so that a large one never has to be in memory as a whole. `seal` gives the length of a piece and the piece apart, because to put them together would take the memory of a large one, such as a layer of the cache, once more. `data(of:)` goes by how a file begins and not by where it is, so all tools read plain and encrypted ones alike, and `rewrite(_:with:)` leaves each as it was.
- **What it doesn't do.** A program that runs under the user's name can start loom and have it read a conversation. A loom without the hardened runtime, such as a build from the source, can be made to load foreign code, and so to give the key away.

### Loan.swift

Plain copies of encrypted files for a command that names them, in the user's own temporary folder. `Shell.run` puts their paths into the command, and in what the command prints it puts the real paths back, so that neither the model nor the user sees any of it. If the command changes or deletes a copy, the same happens to the file (`giveBack`). The copies stay for 10 more seconds, because `open` ends before the app that it starts has read the file. Those of a command that goes on in the background stay until loom ends. If loom is killed, the next one deletes them (`endOld`).

- A script that has such a path in it gets no copy, because the command doesn't name the file. It has to be copied first, such as with `cp`.
- A command that moves something to the Trash gets no copy either (`isForTrash`). It would lie there in the open, while `giveBack` deletes the file itself. So the file goes there as it is, encrypted.
- Only the full path of a file gets a copy, not its name after `cd` and not `*.txt`. Then `isIncomplete` is set, what an encrypted file has in it is left out of the output (`restored`), and the model is told to use full paths or its own tools. Otherwise `grep -r` would find nothing, and the model would believe it.

### Draft.swift

The text being written and where the cursor is, held as `[Character]` plus an index. `insert`, `replaceWord(with:)` and `apply(_:)` change it, driven by a `Key`.

- `move(rows:in:)` and `rows(in:completedBy:)` wrap a flat index into row/column via the private `places(of:in:)`, so wide characters and newlines are handled by `Cell` widths. A word goes to the next row as a whole, unless it is longer than a row. The space before it stays behind the row, in the column before the edge of the box, where only the cursor shows.
- `rest(of:)` tells what a suggestion has after the text, if it begins with that. Capitals and accents don't matter, because many people write without them and models don't. What is written stays as it is, and `rows` shows the rest in gray after it.
- Words end at different places: `word`, which the list of choices completes, goes back to the last space, while `wordStart` and `wordEnd`, for moving and deleting by word, stop at anything but letters and digits.

### Kernels.swift

`Kernels.install()` writes the Metal kernel library out of the running executable, because MLX only loads its kernels from a file and must not touch the GPU before that.

- It reads the `__TEXT,__metallib` section with `getsectiondata` and writes it to `Loom.folder/cache/mlx.metallib`, then sets `GPU.metallib`.
- If the section is missing, it returns silently rather than failing.

### Window.swift, first part

The whole terminal UI for `loom agent`, as one `@MainActor` class. It keeps the conversation as `lines: [Line]` plus `rows: [Row]` laid out for the current width, an input box (`Draft`), a list of `Choice`s above the box, and the state that lets a running model be interrupted or fed while it works. `open()` puts the terminal in raw mode, installs signal handlers, and reads keys on a detached thread into an `AsyncStream` of `Key`; `close()` restores it. `ask()`, `confirm()` and `choose(among:)` suspend on `CheckedContinuation`s stored in `reader`/`asker`, so a single user can drive both the conversation and the model's questions.

**Terminal**

- Turns off `ECHO | ICANON | IEXTEN | ISIG`, plus `IXON | ICRNL`, enters the alternate screen (`1049h`), and enables mouse reporting (`1002h`, `1006h`) and bracketed paste (`2004h`).
- Asks the terminal for its background color (`\e]11;?`) at the start, and again on ctrl-l and when the size changes. The answer comes as `Key.background` and sets `Style.isOnLight`. A terminal that doesn't answer counts as dark.
- For `SIGABRT, SIGBUS, SIGILL, SIGSEGV, SIGTERM, SIGTRAP` it restores the terminal, resets the handler to `SIG_DFL`, then re-raises, so a crash or an outside kill leaves a usable terminal. `SIGHUP` (a closed terminal) only calls `forgetTerminal()`.
- `close()` writes all rows of the conversation to standard output, which leaves the conversation in the terminal's own scrollback.

**Numbers that matter**

- `listHeight = 8`, `rowsAboveWaiting = 2`, `units` allows only minutes and seconds in narrow width.
- The clock task polls every 100 ms, and ends a thought once nothing has been written for 1 second.
- `send()` ignores Enter for 500 ms after a question appears: "An Enter this early was meant for what the user was writing, and could allow something."

**Surprises**

- `write` and `think` take the line still being written out again and put the longer one in its place.
- `confirm()` saves and restores `draft` and `recalled` around the question, so a half-written message survives it.
- Text that arrives at once is taken for dragged files only when it is nothing but existing paths that begin with `/`. Then they are put between backticks, so that it is clear "where a name with spaces ends"; any other text goes in as it is.
- Terminals paste only text. For Ctrl-V, or an empty paste, which some send for Cmd-V, `pastePicture` keeps the picture from the clipboard as an encrypted file (`Shell.keep`) and writes its path, as for a dragged file.
- A command's `aliases` count with or without a slash, but only as the whole message. `send` puts the command's name in their place.
- `suggestion` is what the user may write next, until they send something. The box shows it in gray, as long as it begins with what is written (`completion`). The right arrow or Tab puts it into the box, and Esc hides it. Enter alone never sends it, because the text comes from the model, which may have read it on a web page.
- A thought from which nothing comes for a second is shown as over (`pauseThought`), because nothing else tells that the model went on to write a call. When more of it comes, it goes on in the same line. `add(_:)` ends it for good.
- `choose(among:)` shows the answers in the list above the box, each with a letter. A letter alone marks its answer, and any other text is an answer of the user's own.
- `marked()` skips the first two columns because they are "only a margin".
- A command is recognised by exact name or `name` followed by a space, and the queue is split at the first command (`waiting`), so a message written after a command waits for it.

### Window.swift, second part

The tail of the window: copying the selection, and everything that paints the screen. `copySelection` walks the rows between `selection.from` and `.to`, keeps only the cells whose style contains `.selected`, drops trailing spaces, writes the result to `NSPasteboard.general` and sets `hint = "copied"`. `draw` re-reads the terminal size with `currentSize()`, rebuilds `rows`, and sends only the rows that differ from `shown`, hiding the cursor with `\e[?25l` and restoring it after. `bottom()` assembles what stands below the conversation: the status line, the queue, the stashed line, the choice list, the draft box, then either a hint or the footer: the folder, auto or manual, the effort, how full the context is (yellow from `nearlyFull` on), the model and how the last work went. A narrow window cuts it at the end. `label` is the yes/no prompt or the spinner with the working time.

- `update()` waits 15 ms in a `Task` that nothing cancels, then draws.
- Widths come from the terminal: `boxWidth` is `columns - 7`, and every row is `cut(to:)` to `columns - 1`.
- The scroll bar is only there while the user has scrolled up. Its height is `viewHeight * viewHeight / rows.count`, at least 1.
- What the user asked stays in the first row of the view while what came of it goes by (`heading`), as a sticky header does on a web page: the last message that begins above the view, so further up it is an earlier one. It covers that row, and one that goes on in more rows ends with …. A click on it scrolls to the message. An answer to a question of the model doesn't count (`Line.request(_:isAnswer:)`), as it says less than the message before it. A view of 4 rows or fewer has none.
- `copySelection` gives up on empty text, and `draw` returns without writing when nothing changed.

### Terminal.swift

`enum Terminal` is the one door between the agent and whoever is watching. It forwards to `Window` when there is one, and otherwise writes plain lines to standard output or standard error, without control characters, and without colours when the output is not a terminal. When standard output goes to a program or a file, only the last answer gets there (`finish`). What the model says on the way, and what helpers write, waits in `held` until something follows, and then goes to standard error. Otherwise a script would get an answer that the model takes back afterwards along with the right one. `confirm` asks a yes/no question and returns an `Answer` (`.yes` or `.no(text)`); it flushes pending input first, so keys pressed before the question are no answer to it. `showing(_:during:)` runs work under a status line and keeps a Mac awake while it does, and `interruptible` installs a `SIGINT` handler that only cancels the task, so Ctrl-C stops the work without ending loom.

### Keyboard.swift

`enum Key` names what the user does — text, enter, scroll, press, drag, release, redraw — and `struct Keyboard` turns bytes from standard input into those cases. It reads through `poll` with an optional timeout, in 4096-byte chunks, and `key(from:)` maps single bytes while `keyAfterEscape` and `sequence` decode the multi-byte sequences that begin with `0x1B`. Mouse reports (`<0;12;5>`) become `press`, `drag` or `release`; bracketed paste reads until `\e[201~`. The terminal's answer about its background (`\e]11;rgb:…`) becomes `background(isLight:)`. Keys with no use return nil, and a lone escape is told apart from a prefix by a 30 ms wait.

### Document.swift

`enum Document` turns a file on disk into text, and `struct Known` records what someone has read: a `SHA256Digest` of the text plus an `IndexSet` of lines still missing. PDFs go through `PDFKit`. One that is locked with a password is an error, because all of its pages would seem to be empty. A page whose text is under 20 characters is treated as a scan and sent to `Vision` for recognition, with lines grouped by vertical position and sorted left to right. `editable` refuses a file that is not all text, because saving it again would lose something.

- `sizeLimit` is 100,000,000 bytes; a larger file raises a `CommandError` naming grep, tail or awk.
- `plain` rejects data whose first 8192 bytes contain a zero, and looks for an older encoding when more than half of the characters outside ASCII came out as `\u{FFFD}`. That one has to give back exactly the same bytes, or the file can only be read, not edited.

### Line.swift

Turns text into what the terminal shows. `Style` is an `OptionSet` of looks that becomes an ANSI prefix through its `escape` property; `Cell` is one character with its style and column width, decided by `wcwidth` and by special cases for variation selectors and flags. `Line` holds a `source` (`user`, `thought`, `model`, `tools`, `loom`), a `lead` of marker cells, the `text`, an `indent`, and `details` shown when `isOpen` is set; `rows(in:)` wraps it into `Row`s.

- `Row.joint` records what stood where a row was broken off from the one before, and a space at a break is dropped when the next row would begin with one.
- A line with a `band` gets that background over the whole padded row: `.band` for what the user wrote, `.added` and `.removed` for changes. `.band` is light gray when `Style.isOnLight` is set, with the terminal's own text color, and otherwise dark gray with white text.
- The other colors are fixed ones of the 256, not the terminal's own palette, so that they can be read on a light background and on a dark one: each has a contrast of at least 3.3 on white and on `#1e1e1e`.
- The backgrounds of changes are the only colors of 24 bits, because the 256 have no green and red that are dark enough. Terminal has them since macOS 26.
- `Line.output` is what a command wrote. Closed, it shows the last 3 lines that aren't blank, each cut to one row so that columns stay below each other, and `+ 16 lines` for what can't be seen. It keeps the text and makes the cells of all of it only when a click opens it, because those take many times the memory.
- `Line.request`, `.thought`, `.folded`, `.step`, `.result`, `.note`, `.reply` and `.code` build the different kinds of output; `.reply` strips Markdown, colouring headings, bullets, `**bold**` and `` `code` `` and adding the indent of a list bullet. A link such as `[name](address)` becomes `name (address)`.
- `[Cell].linked` underlines the addresses of web pages, wherever they stand. The mark that ends a sentence isn't part of one, and a closing bracket only when it was opened inside.
- `[Character].cells` colours what stands between backticks, but only if there is something between them (`index > first + 1`).
- Control characters become plain spaces, so the terminal is not steered by what it prints.

### Syntax.swift

`Syntax` colors code line by line: the blocks in the model's replies, changes of files and commands. It runs highlight.js in macOS's own JavaScriptCore, takes apart the HTML that comes back, and turns the names of its parts into `Style`s.

- highlight.js reads only whole texts, but the model writes piece by piece. So it gets only the line at hand, and those before it only while a part is still open at the end of a line, such as a comment, at most 10,000 characters. A line takes about half a millisecond, and at most 45 at the end of a long script in a web page, also with the hardened runtime, which doesn't let JavaScript be compiled.
- That costs a little: in calls that go over several lines, 3 % of the lines of Swift and 13 % of those of C++ have a word in another color than when the whole file is read at once.
- What is shown is always the line itself, and only the colors come from the HTML, one for each Unicode scalar (`colors`). The pattern goes by scalars too: for Swift, the end of an emoji such as 1️⃣ and the `>` of the tag before it are one character. When tags were looked for among those, `- 1️⃣ Install` in YAML ended loom, and a text in JavaScript showed `/span>`.
- `Window` keeps a `Syntax` for the block that the model is in. For the unfinished line it takes a copy (`cells(ofUnfinished:)`), so that only whole lines count for the ones after them. When that would take more than 13 ms for each piece that the model writes, the line gets its colors only at its end. In a change each line stands for itself, because only pieces of the file are shown.
- A line of more than 2,000 characters stays without colors. In a file that is all one line, such as JSON of 400 KB, they would take 7 seconds, in which the window stands still.
- Commands are colored by `Commands` instead, because highlight.js knows only what is built into the shell and leaves the other commands and all options as they are.
- A language that isn't known has one color, `.code`, and in a change none.

### ReplyParser.swift

Splits a model's reply while it writes, into text, thoughts and tool calls, and passes each on through `emit` as a `ChatEvent`. It keeps the token ids it has seen, decodes them for `text` and `turn`, and hands every token to a `TextToolTokenLoopHandler` built from the model's configuration.

- `mayCallTools` decides whether tools are passed to the parser at all; with tool_choice "none" the tools stay in the prompt anyway, because taking them out would change the prompt and lose the cache.
- When a call names a tool that isn't there, `problem(with:)` tells the model which name was wrong and which tools there are. The library only says that the function wasn't present.
- `endThought()` writes a forced ending into the token stream. The text says that without the checking clause, the 35B knew an answer and went on checking it for 13 steps. It speaks only of an answer that a tool has shown, because what the model remembers has to be checked.
- `turn` returns the id of the first call together with a `CachedPrompt.Reply`, cutting the thought off at the reasoning `endDelimiter` when the prompt began inside one.
- Whitespace-only chunks between calls are not sent, so the line break between two calls stays out of what the user sees.

### ToolDefinitions.swift

Builds the JSON schemas the model is told about, as `[JSONValue]` under `Tools`. `helperDefinitions(withWeb:)` is files, search, shell, the web if the helper may have it and, when `canSee` is set, `look_at_picture`; `definitions` adds `monitor`, `for_each` and, when somebody can answer, `ask_user`, plus a `skill` tool listing the skills' names and purposes.

- `Parameter` maps a description to a schema of type `string`, `integer`, `boolean` or `choice`, and `tool(...)` assembles it, sorting the `required` keys.
- `for_each` exists so one call can do the work of many things and keep the answers in a file, and a call with the same task goes on after a stop.
- `LookUps.quickLimit` and `LookUps.researchLimit` are the numbers of searches and pages one request may use.

### Judge.swift

A `@MainActor final class Judge` that asks the model, separately from the conversation, to classify text: whether a command is dangerous, whether it only reads, which skill a request needs, whether a line or message says nothing or changes the course of work, whether an answer from memory says something that could be wrong, whether somebody who has checked an answer found something, whether the user wants something changed or only asks, and whether a task wants something done. It builds a `ChatRequest` out of a system prompt, an ordered list of worked examples and the question, then asks the engine for `leadOfYes` — how far "yes" is ahead — and compares that lead against thresholds.

- Caching: `answers` and `readAnswers` mean the same command gets the same answer, so a script that runs again and again is judged once. `changeAnswers` does the same for requests, because the answer is needed for each new file.
- Thresholds are named constants: `emptyLimit` 0.7, `deedLimit` -1.1 (below 0, because tools a helper doesn't need only cost time), `surety` 1, `farLimit` 0.5, `claimLimit` -0.75, `changeLimit` -1, and `doubt` as the range -1...2.
- `lead(on:under:after:)` asks twice, once with the examples in order and once reversed, and averages, because the order of the examples sways the model.
- Surprises: `isDangerous` only falls back to a free-form `generate` call with effort "high" when the lead lands inside `doubt`, and then anything that is not literally "no" counts as dangerous. For a command that reaches another computer, `judge` first asks with the general instructions plus `farExamples`, and if that lead is not above `farLimit` it asks again under `replaceInstructions`.
- `asLocal` rewrites `ssh host …` into `zsh -c …` and `host:path` into a local path, so the same counts on the user's other computers; anything the ssh config doesn't name belongs to somebody else, and what is sent there is given away. `computers(in:)` intersects the names and addresses that `Computer.all()` finds in `~/.ssh/config` with the words of the command. `localhost`, where a tunnel has its end, isn't one of them, or whatever is sent to a server on this Mac would be judged as if it went over ssh.
- `effect(of:)` comes before the model is asked about a command. It knows the programs of loom's own skills, and which of their tasks only read, or make something new without writing over a file. These run without a question, and those that make something only as long as the user hasn't chosen to be asked about every change. It holds only for a command that is nothing but the program and plain or quoted words, at most after a `cd`, without `;`, `|`, `>` or `$`, that is run by the interpreter it was written for, and whose file is still the one that came with loom. All else is judged like any other command, also `tidy move`, `calendar delete` or `schedule add`. Without it the model stopped many of the harmless ones, because it reads their whole text and finds something in it. Whoever changes such a program has to see whether `programs` and `lookers` still tell the truth.
- `skill(for:among:)` has the model name the one skill that a request needs, and then asks whether it really is for that. More skills hardly make it slower.
- `claims(_:after:)` also sees what was said before, 500 characters of each text (`Conversation.talk`). Without that it took "say it shorter" and "which file was it?" for something new, and the model had to look up again what it had just found. The engine keeps the examples of each kind of question in memory. Those of `claims`, `wantsChange` and `objects` take 0.6 GB together with the 9B.
- Text limits: requests are cut to 2000 characters (skill, deed, a verdict), 1000 (empty, order, an answer). Of a longer request `wantsChange` gets the first 500 and the last 500, because what is wanted often stands after a text that was pasted, or was added later.

### Room.swift

An `enum Room` that decides whether the Mac has enough memory left for a model, since without it macOS swaps the memory of everything that runs and the whole Mac hardly answers. `check(for:with:releasing:)` adds the weight of the model, of its MTP part if there is one, and a reserve, compares that with what is spare, and throws a `CommandError` with the numbers in gigabytes.

- `weights(in:)` reads safetensors headers and sums tensor bytes; if the total exceeds `limit` (about three quarters of the Mac's memory, from `GPU.maxRecommendedWorkingSetBytes()`), it drops tensors whose name contains "embed", because the library then leaves the embedding tables in the files.
- `tensors(in:)` reads the 8-byte header length, then the JSON header, and takes each tensor's first and last data offset.
- `spare` counts free, external and purgeable pages plus half of the internal ones, since macOS can compress them.
- `wait(for:with:)` checks for up to 3 seconds, for when a model may just have been dropped, as macOS takes a moment to have its memory back.
- `forConversations(taking:notCounting:with:)` is what conversations may take in memory: half of what is left for them, and at most the reserve. MLX counts the embedding tables that stay in the files as if they were in memory, so they are taken off first.
- `--force` skips the check entirely.

### SavedPrompts.swift

`SavedPrompts` keeps the conversations a model has already read, as encrypted files under `~/loom/cache/conversations/<model name>`, so a long prompt need not be read again. It is built with `init(for:limit:)`, which stamps the build and the model files, shrinks the folder to `limit` bytes, and reads the beginning of each file; one whose `version` stamp no longer matches, that is damaged or that has an unknown key is deleted. If the Keychain doesn't give the key at all, none is touched, and the engine works without them. `prompt(for:beyond:orNew:)` picks the cached file whose outline shares the longest prefix with the given tokens (ties broken by the fewest tokens, so it loads fastest) and returns it with the shared length; `reply(withCall:)` looks up a stored reply by id; `save(_:)` writes the parts of the prompts given to it, oldest first, deletes files no longer kept, and remembers the new ones, so that a conversation that had to give way in memory is found again.

- Limits: `minimum` is 1024 tokens, and `shrink(to:)` deletes the least recently modified files of *any* model until the folder fits the limit.
- **In a file** the first piece is a `Head` in JSON: `version` (the build stamp plus a stamp of every `json`/`safetensors` file of the model, by size and modification date) and `outline` (`CachedPrompt.Outline`). It alone is read when a model loads. Then comes a piece for each layer: its arrays as MLX writes a safetensors file, but in memory, with its `metaState` and the library's name for its kind as metadata. The library's own `savePromptCache` writes only to a file, where the text would be for a moment in the open. What comes back is the same bit for bit, for Qwen3.5 with and without its MTP layer and for Qwen4.
- 469 MB take 0.28 seconds to save and 0.30 to load, instead of 0.09 and 0.03 without encryption, and about 100 MB more memory meanwhile.
- The `.safetensors` files of older looms are deleted, those of all models, because this build couldn't use them anyway.
- Surprises: file names are plain UUIDs, so the mapping from tokens to a file lives only in the files themselves; `save` re-checks whether a file was already saved by comparing its tokens, and `prompt` touches the file's modification date on use so that `shrink` keeps what is being used.

### Passage.swift

Finds the place that an edit means, also when the model didn't copy it to the letter. `places(of:in:)` returns the exact places, or else those with other quotes, dashes and spaces, or else those whose lines only end in other spaces. `hint(for:new:in:)` helps when there is none.

- The order is opencode's: a later way is only tried when the one before it found nothing, so an exact copy never matches anything else.
- What replaces the passage is taken as the model wrote it, so typographic quotes in a changed passage may become plain ones.
- The hint says that the edit may be done already when the new text is in the file. Otherwise every line of the passage that is somewhere in the file votes for where the passage would begin, and at most 12 lines from the place with the most votes are shown, if at least half of the lines agree.

### Search.swift

What `glob` and `grep` do, without a command that would have to be judged. `paths(like:)` returns the files and folders whose path fits a pattern such as `src/**/*.{ts,tsx}`, or whose name does if the pattern has no slash. `lines(with:include:ignoringCase:)` returns the lines that an `NSRegularExpression` is found in. Text that is no valid expression is looked for as it stands.

- Names fit without regard to capitals and accents (`plain`). Mac programs write the accents in a name apart from their letters, so not even the exact name would fit otherwise. In the text of files capitals count at first, and `Tools` looks again without them only when nothing was found.
- "Nothing found" always says where, and what was left out, or the model tells the user that there is no such thing. A path that doesn't exist and a single file that can't be searched are errors.

- The folder of the conversations has their names in it instead of its files (`Session.listing`), also when the search begins further up. `Vault.data(of:)` opens long outputs.
- Hidden files, `node_modules` and what a `.gitignore` names stay out, but only the `.gitignore` files from `root` downwards count.
- Of the lines in `.gitignore` files that fit a path, the last one counts, so `!keep.log` brings a file back. A pattern with a slash counts from the folder of its `.gitignore`.
- Files of 10 MB or more, and those with a zero byte in the first 8 KB, aren't searched for text.
- Of a line with more than 300 characters only what stands around the match is shown.
- Of a conversation in `~/loom/sessions` only what was said is searched, as `Session.text` has it. Its file is a single line that begins with loom's own instructions, so a word such as "report" was found in all of them, and always there.
- Links to folders are listed as files and not followed, so there are no circles.

### Worklist.swift

`Worklist` splits a list of files or paths into `Part`s of `Piece`s no larger than `partSize` bytes, and records what a helper answered in `~/loom/answers`, so nothing is done twice. If the `.jsonl` file needs a key that this Mac doesn't have, or is damaged, that work is done again. `Piece` holds the text, its name, and a `Known` set of missing lines; `Part` groups pieces and exposes `name`, `title` and `text`. The first 8 bytes of a SHA-256 name everything: the `.jsonl` file comes from the task alone, the `.txt` file from the task, the folder and the list, and a piece from its name and text, so that it is another one as soon as the file changes.

- On disk: one `.txt` per call (the answers, one per line) and one `.jsonl` per task, to which `finish(_:with:changed:)` adds an `Entry` of piece ids and lines. Both are encrypted and written anew each time, so that none is ever cut off.
- Limits: files of 10 MB or more are not read; `parts(of:in:size:)` keeps at most 8 groups waiting to be filled, so that files that stand near each other in the list stay together.
- Surprises: `answers(in:)` treats a leading line matching "none" as no answer at all; `refresh(_:)` reads the files of a part again, because its turn can come hours after the list was made, but not the pieces of a long file, whose lines a helper may have moved since; an entry whose pieces have since changed is ignored, and a piece whose file vanished keeps its old text.

### Picture.swift

`Picture` turns a picture file, or a rectangle of it, into the JPEG data and the description a model sees. It reads the file with ImageIO, applies the optional `area` in the 0-to-`scale` coordinate space, crops, and draws into an sRGB `CGContext` at a token-aligned size, then encodes at 0.9 JPEG quality.

- Limits: `scale` is 1000 in both directions; the pixel budget is `Eyes.tokenLimit * Eyes.tokenSide²`; an area is capped at 4.0× enlargement; a picture thinner than 100:1 is rejected.
- Surprises: transparent pixels would turn black, so the canvas is filled white first; the description tells the model the pixel size, the part it is looking at, and the percentage it sees at.

### DownloadProgress.swift

`DownloadProgress` is what `loom pull` shows while it runs: a `URLSessionTaskDelegate` that redraws a 24-character bar with the percentage, gigabytes done, speed and time left. A `Mutex`-guarded `State` holds the bytes `add(_:)` has counted and the task still in flight, whose `countOfBytesReceived` is added on top.

- Limits: at most 40 samples of (time, bytes) are kept, about ten seconds of history, so the speed follows the network.
- Surprises: nothing is drawn unless `isatty(STDERR_FILENO) == 1`, since a file would gain a line per redraw; the clock starts at the first byte, not while an earlier download is being checked; the 250 ms sleep is cut short only by cancellation.

### Eyes.swift

`Eyes` is the bridge between picture bytes and the token stream a vision model expects. It hashes each picture into a unique negative id, repeats that id once per image token the picture occupies, and substitutes those tokens for the `<|image_pad|>` mark the chat template wrote. It also hands the model the real pixels when asked, and reports how far a picture pushes the text after it.

- **Id and sizing.** `tokens(for:)` builds the id from the first 7 bytes of the picture's SHA256 (`-1 - reduce`), then stores the picture and its size. `pictures` holds those of the requests at work, and is emptied by `forget()` when none is; `sizes` keeps the sizes of all so far.
- **The halving surprise.** `sizes[id]` is set to `frame.h / 2, frame.w / 2` — the frame the processor returns counts patches, and 2 × 2 of them make a token, so this is the picture's size in tokens, not in pixels.
- **Limits.** `tokenLimit` is 1280 tokens per picture and `tokenSide` is 32 pixels, so `prepare(_:)` caps preprocessing at `1280 * 32 * 32` = 1,310,720 pixels. The comment says the reason is speed: the vision part compares each spot with all others.
- **Failure messages.** Bad image data or a preprocessing failure becomes `Failure(status: 400)`; a chat template that leaves a picture out (an unused mark, or pictures left over after substitution) also becomes 400. Anything else from the model becomes 500, except `CancellationError`, which is left alone.
- **`shift(after:)`** walks a slice and, for each run of repeated picture tokens, adds `max(height, width) - height * width`. That is what a picture moves the text after it on by, and it is negative in general since the area is larger than its longer side.
- **`LMOutput.State(shift:forMTP:)`** writes that number under the key `qwen35.ropeDeltas` as an `Int32` array, and sets `mtpEmitFlagKey` when `forMTP` is true. The comment notes Qwen3.5 needs the shift passed in while Qwen4 finds it out by itself.
- **`LanguageModel.read(_:as:into:state:)`** wraps the picture and tokens in an `LMInput`, runs a prefill, and returns the resulting state, or `nil` if the model produced no logits.
