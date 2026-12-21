#!/bin/bash
# Requires a Debug build with testability enabled and a graphical macOS session.
set -euo pipefail
cd "$(dirname "$0")"
d="${DEBUG_PRODUCTS:-$PWD/../../.build/DerivedData/Build/Products/Debug}"
app="$d/VAutoLang.app/Contents/MacOS"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
ffmpeg -v error -f lavfi -i testsrc2=duration=12:size=320x180:rate=24 "$scratch/example.mp4"
for check in LibraryChanges VideoLaneDrag EditHistoryRestart; do
    swiftc -parse-as-library -swift-version 6 -target "$(uname -m)-apple-macos26.0" -I "$d" -F "$d" \
        -Xlinker -rpath -Xlinker "$d" -Xlinker -rpath -Xlinker "$app" \
        -framework VideoLingoCore "$app/VAutoLang.debug.dylib" "$check.swift" -o "$scratch/$check"
    "$scratch/$check" "$scratch/example.mp4" -editChat.speakReplies NO -desk.v1Height 56
done
