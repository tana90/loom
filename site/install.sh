#!/bin/sh
# Installs loom in ~/loom/bin, or brings it up to date. The rest of ~/loom stays as it is.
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

    bin="$HOME/loom/bin"
    mkdir -p "$bin"
    new=$(mktemp -d "$bin/.new.XXXXXX")
    trap 'rm -rf "$new"' EXIT
    echo "Downloading loom ..."
    curl -fsSL "@ADDRESS@/loom.tar.gz" | tar xz -C "$new"

    # The old one stays until the new one is known to be whole, from its author, and to start on this Mac.
    codesign --verify --strict -R='anchor apple generic and certificate leaf[subject.OU] = "92MDU8Z5KL"' \
        "$new/loom.bundle" 2>/dev/null || fail "the download is damaged, try again"
    version=$("$new/loom" --version 2>/dev/null) || fail "macOS doesn't start the new version"
    [ ! -e "$bin/loom.bundle" ] || mv "$bin/loom.bundle" "$new/old"
    mv "$new/loom.bundle" "$new/loom" "$new/LICENSES.txt" "$bin/"

    path='export PATH="$HOME/loom/bin:$PATH"'
    if ! command -v loom >/dev/null && ! grep -qsF "$path" "$HOME/.zprofile"; then
        printf '\n%s\n' "$path" >>"$HOME/.zprofile"
        echo "Added a line to ~/.zprofile, so that Terminal finds loom."
    fi
    echo "$version is installed. If loom is open, close it. Then type in a new Terminal window: loom agent"
}

main
