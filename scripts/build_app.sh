#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

APP_NAME="A3AcousticCalibrator"
BUNDLE_ID="com.a3acoustic.calibrator"
DIST_DIR="$ROOT_DIR/dist"
APP_DIR="$DIST_DIR/${APP_NAME}.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "[build_app] Building release binary..."
swift build -c release --product "$APP_NAME"

BIN_DIR="$(swift build -c release --show-bin-path)"
BIN_PATH="$BIN_DIR/$APP_NAME"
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
ICON_WORK_DIR="$(mktemp -d)"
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

iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns"

echo "[build_app] Codesigning with identity: ${CODESIGN_IDENTITY:--}"
SIGN_ARGS=(--force --deep --sign "${CODESIGN_IDENTITY:--}" --identifier "$BUNDLE_ID" --entitlements "$ROOT_DIR/packaging/A3AcousticCalibrator.entitlements")
if [[ -n "${CODESIGN_IDENTITY:-}" && "${CODESIGN_IDENTITY:-}" != "-" ]]; then
  SIGN_ARGS+=(--options runtime)
fi

codesign "${SIGN_ARGS[@]}" "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"

echo "[build_app] Built and verified: $APP_DIR"
