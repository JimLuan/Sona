#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

APP_DIR="$ROOT_DIR/dist/Sona.app"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT_DIR/packaging/Info.plist.template" 2>/dev/null || echo "1.0.0")"
ARCH="$(uname -m)"
DMG_NAME="Sona-${VERSION}-${ARCH}.dmg"
DMG_PATH="$ROOT_DIR/dist/$DMG_NAME"
VOL_NAME="Sona"

if [[ ! -d "$APP_DIR" ]]; then
  "$ROOT_DIR/scripts/build_app.sh"
fi

STAGING_DIR="$(mktemp -d /tmp/sona-dmg.XXXXXX)"
cleanup() { rm -rf "$STAGING_DIR"; }
trap cleanup EXIT

cp -R "$APP_DIR" "$STAGING_DIR/Sona.app"
ln -s /Applications "$STAGING_DIR/Applications"

rm -f "$DMG_PATH" "$ROOT_DIR/dist/Sona.dmg" "$ROOT_DIR/dist/A3AcousticCalibrator.dmg"
rm -rf "$ROOT_DIR/dist/A3AcousticCalibrator.app"

echo "[build_dmg] Creating UDZO disk image at $DMG_PATH..."
hdiutil create \
  -volname "$VOL_NAME" \
  -srcfolder "$STAGING_DIR" \
  -ov \
  -format UDZO \
  "$DMG_PATH"

hdiutil verify "$DMG_PATH"
(cd "$ROOT_DIR/dist" && shasum -a 256 "$DMG_NAME" > SHA256SUMS.txt)
echo "[build_dmg] Built and verified: $DMG_PATH"
echo "[build_dmg] Wrote checksum: $ROOT_DIR/dist/SHA256SUMS.txt"
