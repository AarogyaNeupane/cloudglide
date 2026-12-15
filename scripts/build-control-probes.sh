#!/bin/bash
# Build disposable QA tools only. No account, desktop or network access.
set -euo pipefail
cd "$(dirname "$0")/.."
out="$PWD/.build/control-qa"
fixture="$out/Palette.app/Contents"
release="$PWD/.build/release"
test -x "$release/cloudglide" || { echo "Run scripts/build-app.sh release first." >&2; exit 1; }
mkdir -p "$fixture/MacOS"
cat > "$fixture/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>org.example.disposablepalette</string>
<key>CFBundleExecutable</key><string>Palette</string>
<key>CFBundleName</key><string>Palette</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
</dict></plist>
PLIST
swiftc -O -parse-as-library scripts/ControlFixture.swift -o "$fixture/MacOS/Palette"
codesign --force --sign - "$out/Palette.app"
swiftc -O -swift-version 6 scripts/MeasureFixture.swift -o "$out/measure"
swiftc -O -parse-as-library -swift-version 6 -target arm64-apple-macos14.0 \
    -I "$release" -F "$release" -L "$release" \
    -lCloudglideCore -lCloudglideProviders -lCloudglideMacOS -lsqlite3 \
    -framework CTranscribe -Xlinker -rpath -Xlinker @executable_path/Cloudglide.app/Contents/Frameworks \
    -Xlinker -rpath -Xlinker @executable_path/../release \
    scripts/ControlProbe.swift -o "$out/probe"
COPYFILE_DISABLE=1 tar --no-xattrs -czf "$out/tools.tgz" -C "$out" Palette.app measure probe
echo "Disposable guest tools built in $out"
