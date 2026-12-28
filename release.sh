#!/bin/sh
# Makes dist/, the folder for the website: the pages, the script that curl gets, and loom itself.
# Usage: ./release.sh <address of that folder>, such as https://example.com/loom
set -eu
cd "$(dirname "$0")"
address=${1:?"the address of the page is missing, such as https://example.com/loom"}

# A program shows where it was built, so that is a folder without anybody's name.
build=/private/tmp/loom
mkdir -p "$build"
rsync -a --delete --exclude .build --exclude bin --exclude dist --exclude .DS_Store ./ "$build/"
"$build/build.sh"

rm -rf dist
rsync -a --exclude .DS_Store site/ dist/
new=$(mktemp -d)
trap 'rm -rf "$new"' EXIT
strip -x "$build/bin/loom" -o "$new/loom"
codesign --force --sign - "$new/loom"
# Everything in loom that others wrote may be passed on, but only with these texts.
(cd "$build/.build/checkouts" && find . -type f \( -iname 'LICENSE*' -o -iname 'NOTICE*' -o -iname 'ACKNOWL*' \) |
    sort | while read -r file; do printf '\n===== %s\n\n' "${file#./}"; cat "$file"; done) >"$new/LICENSES.txt"
COPYFILE_DISABLE=1 tar czf dist/loom.tar.gz --no-xattrs -C "$new" loom LICENSES.txt

version=$("$new/loom" --version)
sum=$(shasum -a 256 dist/loom.tar.gz | cut -d ' ' -f 1)
size=$(($(stat -f %z dist/loom.tar.gz) / 1000000))
find dist -type f \( -name '*.html' -o -name '*.sh' \) -exec sed -i '' \
    -e "s#@ADDRESS@#${address%/}#g" -e "s#@SUM@#$sum#g" -e "s#@SIZE@#$size#g" \
    -e "s#@VERSION@#$version#g" \
    -e "s#@DATE@#$(LC_ALL=C date '+%-d %B %Y')#g" {} +
# Browsers show a text, but save a script.
cp dist/install.sh dist/install.txt
