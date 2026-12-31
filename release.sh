#!/bin/sh
# Makes dist/, the folder for the website: the pages, the script that curl gets, and loom itself.
# Usage: ./release.sh <address of that folder>, such as https://example.com/loom
set -eu
cd "$(dirname "$0")"
address=${1:?"the address of the page is missing, such as https://example.com/loom"}
[ -f loom.provisionprofile ] || {
    echo "loom.provisionprofile is missing: the Developer ID profile for studio.mockapp.loom from Apple" >&2
    exit 1
}

# A program shows where it was built, so that is a folder without anybody's name.
build=/private/tmp/loom
mkdir -p "$build"
rsync -a --delete --exclude .build --exclude bin --exclude dist --exclude .DS_Store ./ "$build/"
"$build/build.sh"

rm -rf dist
rsync -a --exclude .DS_Store site/ dist/
new=$(mktemp -d)
trap 'rm -rf "$new"' EXIT
# iCloud Keychain is only for programs with a profile from Apple, and that has to be beside the program in a
# folder like an app's. The link beside it is what people start.
bundle="$new/loom.bundle"
mkdir -p "$bundle/Contents/MacOS"
cp Info.plist "$bundle/Contents/"
cp loom.provisionprofile "$bundle/Contents/embedded.provisionprofile"
strip -x "$build/bin/loom" -o "$bundle/Contents/MacOS/loom"
ln -s loom.bundle/Contents/MacOS/loom "$new/loom"
# The name stays the same in all versions, so that macOS knows an update for the same program.
codesign --force --timestamp --options runtime --entitlements loom.entitlements \
    --identifier studio.mockapp.loom \
    --sign "Developer ID Application: Tana IntelSoft SRL (92MDU8Z5KL)" "$bundle"
# With a wrong profile, macOS doesn't even start it.
version=$("$new/loom" --version)
# Apple takes a zip but no tar.
ditto -c -k --keepParent "$bundle" "$new/loom.zip"
xcrun notarytool submit "$new/loom.zip" --keychain-profile loom --wait
# With Apple's approval in the bundle, macOS doesn't have to ask Apple for it.
xcrun stapler staple "$bundle"
codesign --verify --check-notarization -R=notarized "$bundle"
# Everything in loom that others wrote may be passed on, but only with these texts.
(cd "$build" && find .build/checkouts Vendor -type f \
    \( -iname 'LICENSE*' -o -iname 'NOTICE*' -o -iname 'ACKNOWL*' \) | sort |
    while read -r file; do printf '\n===== %s\n\n' "${file#.build/checkouts/}"; cat "$file"; done) >"$new/LICENSES.txt"
COPYFILE_DISABLE=1 tar czf dist/loom.tar.gz --no-xattrs -C "$new" loom loom.bundle LICENSES.txt

sum=$(shasum -a 256 dist/loom.tar.gz | cut -d ' ' -f 1)
size=$(($(stat -f %z dist/loom.tar.gz) / 1000000))
find dist -type f \( -name '*.html' -o -name '*.sh' \) -exec sed -i '' \
    -e "s#@ADDRESS@#${address%/}#g" -e "s#@SUM@#$sum#g" -e "s#@SIZE@#$size#g" \
    -e "s#@VERSION@#$version#g" \
    -e "s#@DATE@#$(LC_ALL=C date '+%-d %B %Y')#g" {} +
# Browsers show a text, but save a script.
cp dist/install.sh dist/install.txt
