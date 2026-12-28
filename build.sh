#!/bin/sh
# Builds bin/loom, a single file that needs nothing beside it.
set -eu
cd "$(dirname "$0")"

swift package resolve

export LOOM_KERNELS="$PWD/.build/mlx.metallib"
find .build/checkouts/mlx-swift/Source/Cmlx/mlx-generated/metal -name '*.metal' -print0 |
    xargs -0 xcrun -sdk macosx metal -fno-fast-math -Wno-c++17-extensions -Wno-c++20-extensions \
        -mmacosx-version-min=26.0 -o "$LOOM_KERNELS"

swift build -c release --product loom
mkdir -p bin
# macOS kills a program whose file is overwritten, so the old file goes first.
rm -f bin/loom
cp "$(swift build -c release --show-bin-path)/loom" bin/loom
ls -lh bin/loom
