# loom

A local AI model for your Mac, in a single program. Ask it something, let it work in your folders, or connect
your own tools to it.

```
 › What is in here? Does it build?

● $ ls && swift build
  ⎿  Package.swift  Sources
     Build complete! (3.12s)

● A Swift package with one program, hello. It builds without warnings.
```

- **An agent in the terminal.** It reads and writes files, runs commands, looks at pictures and searches the web.
  Before something that looks dangerous, such as deleting or sending, it says what it is about to do and asks you.
- **A server for other programs.** It takes chat completions as OpenAI's does, with streaming, tools and pictures.
- **One model for all windows.** Open as many as you like: the model is in memory only once.
- **Private.** The model runs on your Mac. Only what the agent does on the web or on other computers goes out.
  Only loom can read what it keeps of your conversations, also on your other Macs if you use iCloud Keychain. The
  [help page](https://mockapp.studio/loom/help/#privacy) tells what that covers and what it doesn't.
- **Everything in one place.** Models, settings, skills and conversations are in `~/loom`. To remove loom, delete
  that folder, its line in `~/.zprofile` and `loom conversations` in the app Keychain Access. Under iCloud, that
  deletes it on all your Macs.

## Install

It needs a Mac with Apple silicon, macOS 26 and 16 GB of memory.

```sh
curl -fsSL https://mockapp.studio/loom/install.sh | sh
```

Then, in a new Terminal window, set it up and get a model once. This one takes about 6 GB of disk:

```sh
loom init
loom pull Qwen3.5-9B-MLX-4bit
```

To keep everything on another disk, name it: `loom init /Volumes/MyDisk`. You can also drag the disk from the Finder
into the window after `loom init`.

With 36 GB of memory or more, `Qwen4-35B-A3B-4bit` is clearly better at code and long work. It takes about 32 GB of disk.

## Start

```sh
cd ~/Documents
loom agent                          # talk to it, and let it work in this folder
loom ~/Documents                    # the same, from anywhere
loom agent -p "Sum up report.pdf"   # one request, for scripts
loom serve                          # for other programs, at http://127.0.0.1:5666/v1
loom where                          # show the folder with all that it keeps
loom key                            # open your conversations on a Mac without iCloud Keychain
loom update                         # get the latest one
loom reskill                        # put back the skills that come with it
loom                                # shows all commands and options
```

In the agent, type `/` to see its commands. After an answer it suggests what you could write next, and tab takes
that. It asks before every change. Shift-tab switches to auto, where it asks only before what may be dangerous. The
[help page](https://mockapp.studio/loom/help/) explains keys, settings, skills and long work.

The model can be wrong, also about what is dangerous, so keep a backup of what matters. The server has no password:
open it to your network with `--host 0.0.0.0` only if you trust everyone in it.

## Build it yourself

I use Xcode 27.3, with its Metal toolchain (`xcodebuild -downloadComponent MetalToolchain`):

```sh
git clone https://github.com/tana90/loom.git
cd loom
./build.sh        # makes bin/loom, a single file
```

This one can't use iCloud Keychain, which needs a signature with a profile from Apple. To open your conversations
on another Mac, use `loom key`.

How the code works is in [DOCUMENTATION.md](DOCUMENTATION.md). loom is built on
[MLX Swift](https://github.com/ml-explore/mlx-swift), [MLX Swift LM](https://github.com/ml-explore/mlx-swift-lm),
[highlight.js](https://github.com/highlightjs/highlight.js) and
[Swift Transformers](https://github.com/huggingface/swift-transformers).
