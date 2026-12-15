#!/bin/bash
set -euo pipefail
dest="$1"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
icons="$tmp/Cloudglide.iconset"
mkdir "$icons"
sips -s format png assets/icon.svg --out "$tmp/master.png" >/dev/null
for size in 16 32 128 256 512; do
  sips -Z "$size" "$tmp/master.png" --out "$icons/icon_${size}x${size}.png" >/dev/null
  sips -Z "$((size*2))" "$tmp/master.png" --out "$icons/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns -o "$dest" "$icons"
