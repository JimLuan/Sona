#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PRODUCT_NAME="Sona"
APP_NAME="Sona"
BUNDLE_ID="com.jimluan.sona"
DIST_DIR="$ROOT_DIR/dist"
APP_DIR="$DIST_DIR/${APP_NAME}.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "[build_app] Building release binary..."
# shellcheck disable=SC2086
swift build -c release ${SWIFT_BUILD_EXTRA_ARGS:-} --product "$PRODUCT_NAME"

# shellcheck disable=SC2086
BIN_DIR="$(swift build -c release ${SWIFT_BUILD_EXTRA_ARGS:-} --show-bin-path)"
BIN_PATH="$BIN_DIR/$PRODUCT_NAME"
if [[ ! -x "$BIN_PATH" ]]; then
  echo "[build_app] ERROR: release binary not found at $BIN_PATH" >&2
  exit 1
fi

echo "[build_app] Assembling $APP_DIR..."
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
cp "$BIN_PATH" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"
cp "$ROOT_DIR/packaging/Info.plist.template" "$CONTENTS_DIR/Info.plist"

echo "[build_app] Generating AppIcon.icns..."
ICON_WORK_DIR="$(mktemp -d /tmp/sona-icon.XXXXXX)"
cleanup() { rm -rf "$ICON_WORK_DIR"; }
trap cleanup EXIT
ICON_SRC="$ICON_WORK_DIR/AppIcon_1024.png"
ICONSET_DIR="$ICON_WORK_DIR/AppIcon.iconset"
mkdir -p "$ICONSET_DIR"

swift "$ROOT_DIR/packaging/generate_icon.swift" "$ICON_SRC"

for sz in 16 32 128 256 512; do
  sips -z "$sz" "$sz" "$ICON_SRC" --out "$ICONSET_DIR/icon_${sz}x${sz}.png" >/dev/null
  sz2=$((sz * 2))
  sips -z "$sz2" "$sz2" "$ICON_SRC" --out "$ICONSET_DIR/icon_${sz}x${sz}@2x.png" >/dev/null
done

if ! iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns" 2>/dev/null; then
  python3 - "$ICONSET_DIR" "$RESOURCES_DIR/AppIcon.icns" << 'PYEOF'
import pathlib, struct, sys
iconset, out_path = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
mapping = [
    ("icp4", "icon_16x16.png"),
    ("icp5", "icon_32x32.png"),
    ("ic11", "icon_16x16@2x.png"),
    ("ic12", "icon_32x32@2x.png"),
    ("ic07", "icon_128x128.png"),
    ("ic13", "icon_128x128@2x.png"),
    ("ic08", "icon_256x256.png"),
    ("ic14", "icon_256x256@2x.png"),
    ("ic09", "icon_512x512.png"),
    ("ic10", "icon_512x512@2x.png"),
]
chunks = []
for ostype, fname in mapping:
    data = (iconset / fname).read_bytes()
    chunks.append(ostype.encode("ascii") + struct.pack(">I", 8 + len(data)) + data)
body = b"".join(chunks)
out_path.write_bytes(b"icns" + struct.pack(">I", 8 + len(body)) + body)
PYEOF
fi

echo "[build_app] Codesigning with identity: ${CODESIGN_IDENTITY:--}"
SIGN_ARGS=(--force --deep --sign "${CODESIGN_IDENTITY:--}" --identifier "$BUNDLE_ID" --entitlements "$ROOT_DIR/packaging/Sona.entitlements")
if [[ -n "${CODESIGN_IDENTITY:-}" && "${CODESIGN_IDENTITY:-}" != "-" ]]; then
  SIGN_ARGS+=(--options runtime)
fi

codesign "${SIGN_ARGS[@]}" "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"

echo "[build_app] Built and verified: $APP_DIR"
