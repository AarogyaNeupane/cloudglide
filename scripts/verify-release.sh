#!/usr/bin/env bash
# Read-only distribution checks for the same artifact users will download.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
version="${1:?Expected a release version such as 0.6.0}"
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "Expected a three-part version." >&2
  exit 2
fi
cd "$root/dist"
name="Cloudglide-$version-macos-arm64.dmg"
test -s "$name"
test -s "$name.sha256"
if [[ "$(shasum -a 256 "$name")" != "$(cat "$name.sha256")" ]]; then
  echo "The release checksum or filename does not match." >&2
  exit 1
fi
identity='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "J5T6L3M274"'
codesign --verify --strict -R="$identity" "$name"
temporary="$(mktemp -d "${TMPDIR:-/tmp}/cloudglide-release.XXXXXX")"
mountpoint="$temporary/disk"
cleanup() {
  if [[ -d "$mountpoint" ]]; then
    hdiutil detach "$mountpoint" -quiet || return 1
  fi
  rmdir "$temporary"
}
trap cleanup EXIT
hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$mountpoint" "$name" >/dev/null
app="$mountpoint/Cloudglide.app"
test ! -L "$app"
test "$(readlink "$mountpoint/Applications")" = "/Applications"
test -s "$app/Contents/Resources/Cloudglide.icns"
test "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" = "$version"
codesign --verify --deep --strict -R="$identity and identifier \"dev.cloudglide.desktop\"" "$app"
lipo -verify_arch arm64 "$app/Contents/MacOS/Cloudglide"
for item in "$name" "$app" "$app/Contents/Frameworks/CTranscribe.framework"; do
  info="$(codesign -dvv "$item" 2>&1)"
  if ! grep -q '^Timestamp=' <<<"$info"; then
    echo "Missing secure timestamp on $(basename "$item")." >&2
    exit 1
  fi
done
xcrun stapler validate "$name"
spctl --assess --type open --context context:primary-signature --verbose=2 "$name"
echo "Verified $name for distribution."
