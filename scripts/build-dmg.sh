#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Cloudglide"
VERSION="${1:-0.5.0}"
NOTARY_PROFILE="${CLOUDGLIDE_NOTARY_PROFILE:-}"

DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/${APP_NAME}.app"
DMG_NAME="${APP_NAME}-${VERSION}-macos-arm64.dmg"
DMG_PATH="$DIST_DIR/$DMG_NAME"
STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cloudglide-dmg-stage.XXXXXX")"
RW_DMG="$(mktemp -u "${TMPDIR:-/tmp}/cloudglide-rw.XXXXXX").dmg"

cleanup() {
  rm -rf "$STAGE_DIR" "$RW_DMG"
}
trap cleanup EXIT

if [[ ! -d "$APP_BUNDLE" ]]; then
  echo "Error: $APP_BUNDLE not found. Run ./scripts/build-app.sh release first." >&2
  exit 1
fi

if [[ "$(plutil -extract CFBundleShortVersionString raw "$APP_BUNDLE/Contents/Info.plist")" != "$VERSION" ]]; then
  echo "Release version does not match the built application." >&2
  exit 1
fi
codesign --verify --deep --strict "$APP_BUNDLE"
test -s "$APP_BUNDLE/Contents/Resources/Cloudglide.icns"
IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"
SIGN_IDENTITY="${CLOUDGLIDE_SIGN_IDENTITY:-$(awk -F'"' '/Developer ID Application:/ {print $2; exit}' <<<"$IDENTITIES")}"

echo "Staging drag-to-Applications DMG..."
cp -RX "$APP_BUNDLE" "$STAGE_DIR/${APP_NAME}.app"
ln -s /Applications "$STAGE_DIR/Applications"

rm -f "$DMG_PATH" "${DMG_PATH}.sha256"

# Create writable DMG first so Finder layout can be styled cleanly if WindowServer is available.
hdiutil create \
  -volname "$APP_NAME" \
  -srcfolder "$STAGE_DIR" \
  -ov \
  -format UDRW \
  "$RW_DMG" >/dev/null

MOUNT_DIR=""
if ATTACH_OUT="$(hdiutil attach -readwrite -noverify -noautoopen "$RW_DMG" 2>/dev/null)"; then
  MOUNT_DIR="$(awk '/\/Volumes\// {for (i=3; i<=NF; i++) printf (i==3 ? "%s" : " %s"), $i; print ""; exit}' <<<"$ATTACH_OUT")"
  if [[ -n "$MOUNT_DIR" && -d "$MOUNT_DIR" ]]; then
    osascript >/dev/null 2>&1 <<OSA || true
tell application "Finder"
  tell disk "$APP_NAME"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {240, 180, 780, 500}
    set viewOptions to the icon view options of container window
    set arrangement of viewOptions to not arranged
    set icon size of viewOptions to 96
    set position of item "${APP_NAME}.app" of container window to {150, 155}
    set position of item "Applications" of container window to {390, 155}
    close
    open
    update without registering applications
    delay 1
    close
  end tell
end tell
OSA
    sync
    hdiutil detach "$MOUNT_DIR" -quiet || hdiutil detach "$MOUNT_DIR" -force -quiet || true
  fi
fi

# Convert to compressed read-only UDZO DMG.
hdiutil convert "$RW_DMG" -format UDZO -imagekey zlib-level=9 -o "$DMG_PATH" >/dev/null

if [[ -n "$SIGN_IDENTITY" ]]; then
  echo "Signing DMG with identity: $SIGN_IDENTITY"
  codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG_PATH"
  codesign --verify --verbose=2 "$DMG_PATH"
fi

if [[ -n "$NOTARY_PROFILE" ]]; then
  echo "Submitting DMG for Apple notarization (profile: $NOTARY_PROFILE)..."
  xcrun notarytool submit "$DMG_PATH" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$DMG_PATH"
  xcrun stapler validate "$DMG_PATH"
fi

(cd "$DIST_DIR" && shasum -a 256 "$DMG_NAME") > "${DMG_PATH}.sha256"
echo "Built DMG: $DMG_PATH"
cat "${DMG_PATH}.sha256"
