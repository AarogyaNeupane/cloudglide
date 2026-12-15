#!/bin/bash
# Build the QA-only drag-and-drop probe against the release libraries. Not part of the product.
set -euo pipefail
cd "$(dirname "$0")/../.."
release="$PWD/.build/release"
out="$PWD/.build/drag-drop-qa"
test -f "$release/libCloudglideMacOS.a" || { echo "Run swift build -c release first." >&2; exit 1; }
mkdir -p "$out"
swiftc -O -parse-as-library -swift-version 6 -target arm64-apple-macos14.0 \
    -I "$release" -I "$release/Modules" -F "$release" -L "$release" \
    -lCloudglideCore -lCloudglideMacOS -lsqlite3 \
    scripts/drag-drop/DragDropProbe.swift -o "$out/probe"
echo "$out/probe"
