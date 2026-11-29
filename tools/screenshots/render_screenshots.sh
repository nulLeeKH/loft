#!/usr/bin/env bash
# Renders the real LOFT SwiftUI views offscreen into 2x PNGs, then frames them for publishing.
# No window is put on screen, no NAS is contacted and Package.swift is left untouched:
# the views are compiled with swiftc into a throwaway renderer under .build/screenshots.
#
# Usage: tools/screenshots/render_screenshots.sh [output-dir]   (default: assets/screenshots)
#   Requires python3 with Pillow for framing (tools/screenshots/frame_screenshots.py).

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

OUTPUT_DIR="${1:-assets/screenshots}"
BUILD_DIR=".build/screenshots"
RAW_DIR="$BUILD_DIR/raw"
SWIFT_FLAGS=(-swift-version 6 -O -parse-as-library -target "$(uname -m)-apple-macosx15.0")

rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR/modules" "$RAW_DIR" "$OUTPUT_DIR"

build_module() {
    local name="$1"
    shift
    swiftc "${SWIFT_FLAGS[@]}" -module-name "$name" -emit-module -emit-module-path "$BUILD_DIR/modules/$name.swiftmodule" \
        -emit-library -static -o "$BUILD_DIR/lib$name.a" -I "$BUILD_DIR/modules" "$@"
}

printf '==> Compiling LOFTCore and LOFTPlatform\n'
build_module LOFTCore Sources/LOFTCore/*.swift
build_module LOFTPlatform Sources/LOFTPlatform/*.swift

printf '==> Compiling the renderer with the LOFT views\n'
VIEW_SOURCES=()
for source in Sources/LOFT/*.swift; do
    [[ "$(basename "$source")" == LOFTMain.swift ]] || VIEW_SOURCES+=("$source")
done
swiftc "${SWIFT_FLAGS[@]}" -module-name LOFTScreenshots -I "$BUILD_DIR/modules" -L "$BUILD_DIR" -lLOFTCore -lLOFTPlatform \
    "${VIEW_SOURCES[@]}" tools/screenshots/render_screenshots.swift -o "$BUILD_DIR/render_screenshots"

# The menubar glyphs are looked up in the SwiftPM resource bundle beside the executable.
mkdir -p "$BUILD_DIR/LOFT_LOFT.bundle/Contents/Resources"
cp -R Sources/LOFT/Resources/icons "$BUILD_DIR/LOFT_LOFT.bundle/Contents/Resources/icons"

printf '==> Rendering offscreen\n'
"$BUILD_DIR/render_screenshots" "$RAW_DIR"

printf '==> Framing into %s\n' "$OUTPUT_DIR"
python3 tools/screenshots/frame_screenshots.py "$RAW_DIR" "$OUTPUT_DIR"
