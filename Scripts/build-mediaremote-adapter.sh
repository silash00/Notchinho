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

# Same minimum macOS as the app (project.yml). Without it cmake targets the build
# machine's SDK version and dyld refuses to load the framework on older systems.
DEPLOYMENT_TARGET="$(sed -n 's/^ *macOS: *"\{0,1\}\([0-9][0-9.]*\)"\{0,1\} *$/\1/p' "$ROOT/project.yml" | head -n 1)"
if [ -z "$DEPLOYMENT_TARGET" ]; then
    echo "could not read the macOS deployment target from project.yml" >&2
    exit 1
fi

command -v cmake >/dev/null || { echo "cmake not found: brew install cmake" >&2; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

git clone --quiet --depth 1 --branch "$TAG" --recurse-submodules \
    https://github.com/ungive/mediaremote-adapter.git "$WORK/src"
ACTUAL="$(git -C "$WORK/src" rev-parse HEAD)"
if [ "$ACTUAL" != "$COMMIT" ]; then
    echo "mediaremote-adapter $TAG is $ACTUAL, expected $COMMIT; refusing to build" >&2
    exit 1
fi
cmake -S "$WORK/src" -B "$WORK/build" -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES="arm64;x86_64" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" >/dev/null
cmake --build "$WORK/build" --config Release -j "$(sysctl -n hw.ncpu)" >/dev/null

rm -rf "$OUT"
mkdir -p "$OUT"
cp -R "$WORK/build/MediaRemoteAdapter.framework" "$OUT/"
cp "$WORK/src/bin/mediaremote-adapter.pl" "$OUT/"
cp "$WORK/src/LICENSE" "$OUT/LICENSE"
# Written last: the Makefile treats this file as "adapter built".
printf 'tag=%s\ncommit=%s\ndeployment_target=%s\n' "$TAG" "$COMMIT" "$DEPLOYMENT_TARGET" > "$OUT/VERSION"
echo "MediaRemoteAdapter $TAG (macOS $DEPLOYMENT_TARGET+) -> $OUT"
