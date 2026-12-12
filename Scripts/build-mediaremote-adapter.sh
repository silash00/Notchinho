#!/bin/bash
# Builds ungive/mediaremote-adapter (BSD-3-Clause) at a pinned tag and places the
# framework, Perl script and licence in Vendor/MediaRemoteAdapter, which the app
# bundles as a resource. Requires cmake (brew install cmake).
set -euo pipefail

TAG="v0.9.1"
# Tags can be moved; the build only proceeds if the tag still points at this commit.
COMMIT="ca788dc4375c50433e64c7891a8002eda2018a3d"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/Vendor/MediaRemoteAdapter"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

command -v cmake >/dev/null || { echo "cmake not found: brew install cmake" >&2; exit 1; }

git clone --quiet --depth 1 --branch "$TAG" --recurse-submodules \
    https://github.com/ungive/mediaremote-adapter.git "$WORK/src"
ACTUAL="$(git -C "$WORK/src" rev-parse HEAD)"
if [ "$ACTUAL" != "$COMMIT" ]; then
    echo "mediaremote-adapter $TAG is $ACTUAL, expected $COMMIT; refusing to build" >&2
    exit 1
fi
cmake -S "$WORK/src" -B "$WORK/build" -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES="arm64;x86_64" >/dev/null
cmake --build "$WORK/build" --config Release -j "$(sysctl -n hw.ncpu)" >/dev/null

rm -rf "$OUT"
mkdir -p "$OUT"
cp -R "$WORK/build/MediaRemoteAdapter.framework" "$OUT/"
cp "$WORK/src/bin/mediaremote-adapter.pl" "$OUT/"
cp "$WORK/src/LICENSE" "$OUT/LICENSE"
echo "$TAG" > "$OUT/VERSION"
echo "MediaRemoteAdapter $TAG -> $OUT"
