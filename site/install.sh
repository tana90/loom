#!/bin/sh
# Installs loom in ~/loom, or brings it up to date. What you have changed there stays as it is.
#   curl -fsSL @ADDRESS@/install.sh | sh
set -eu

fail() {
    echo "loom: $1" >&2
    exit 1
}

# In a function, so that nothing runs when the download of this script breaks off in the middle.
main() {
    [ "$(sysctl -n hw.optional.arm64 2>/dev/null)" = 1 ] || fail "it needs a Mac with Apple silicon"
    [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 26 ] || fail "it needs macOS 26 or newer"
    memory=$(($(sysctl -n hw.memsize) / 1024 / 1024 / 1024))
    [ "$memory" -ge 16 ] || echo "This Mac has $memory GB of memory, and the model below needs 16."

    bin="$HOME/loom/bin"
    [ -e "$bin/loom" ] && update=yes || update=
    mkdir -p "$bin"
    new=$(mktemp -d "$bin/.new.XXXXXX")
    trap 'rm -rf "$new"' EXIT
    echo "Downloading loom ..."
    curl -fsSL "@ADDRESS@/loom.tar.gz" -o "$new/loom.tar.gz"
    echo "@SUM@  $new/loom.tar.gz" | shasum -a 256 -c - >/dev/null 2>&1 || fail "the download is damaged, try again"
    tar xzf "$new/loom.tar.gz" -C "$new"
    if cmp -s "$new/loom" "$bin/loom"; then
        echo "You already have the latest one, $("$bin/loom" --version)."
        return
    fi
    # Moved into place, because macOS kills a program whose file is written over.
    mv "$new/loom" "$new/LICENSES.txt" "$bin/"
    if [ -n "$update" ]; then
        echo "Updated to $("$bin/loom" --version). Close the ones that are open and start them again."
        echo "Your skills stay as they are. To get those that come with this version, type: loom reskill"
        return
    fi

    path='export PATH="$HOME/loom/bin:$PATH"'
    other=$(command -v loom || true)
    if [ -n "$other" ] && [ "$other" != "$bin/loom" ]; then
        echo "There is another loom at $other. The new one is $bin/loom."
    elif [ "${SHELL##*/}" != zsh ]; then
        echo "Add this line to the settings of your shell: $path"
    elif ! grep -qsF "$path" "$HOME/.zprofile"; then
        printf '\n%s\n' "$path" >>"$HOME/.zprofile"
        echo "Added a line to ~/.zprofile, so that Terminal finds loom."
    fi
    # Somebody may only have lost the program, or have built another one.
    if "$bin/loom" list >/dev/null 2>&1; then
        echo "loom is installed, and set up already. Open a new Terminal window and type: loom agent"
        return
    fi
    cat <<'END'

loom is installed. Open a new Terminal window. Type these lines there one after
the other, and press enter after each:

  loom init                        makes a folder for all that loom keeps
  loom pull Qwen3.5-9B-MLX-4bit    gets a model, about 6 GB, only once
  loom agent                       starts it

Is there little room on this Mac? Then keep it all on another disk. For the
first line, type loom init and a space, drag the disk from the Finder into
the window, and press enter.
END
}

main
