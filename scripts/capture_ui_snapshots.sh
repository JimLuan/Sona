#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

OUT_DIR="${1:-$ROOT_DIR/dist/snapshots}"
APP_BIN="$ROOT_DIR/dist/A3AcousticCalibrator.app/Contents/MacOS/A3AcousticCalibrator"

# 1. Hard gate: verify Screen Recording permission via CGPreflightScreenCaptureAccess()
if ! swift -e 'import CoreGraphics; import Foundation; exit(CGPreflightScreenCaptureAccess() ? 0 : 1)'; then
  echo "VISUAL_UNVERIFIED / BLOCKED: Screen Recording permission (CGPreflightScreenCaptureAccess) is not granted for this process." >&2
  exit 2
fi

if [[ ! -x "$APP_BIN" ]]; then
  "$ROOT_DIR/scripts/build_app.sh"
fi

mkdir -p "$OUT_DIR"

validate_png() {
  local png_path="$1"
  if [[ ! -f "$png_path" ]]; then
    echo "VISUAL_UNVERIFIED / BLOCKED: Missing snapshot file $png_path" >&2
    return 1
  fi
  local byte_size
  byte_size="$(stat -f%z "$png_path")"
  if [[ "$byte_size" -lt 10240 ]]; then
    echo "VISUAL_UNVERIFIED / BLOCKED: Snapshot too small (${byte_size} bytes) at $png_path" >&2
    return 1
  fi
  if ! swift - "$png_path" <<'SWIFT'
import CoreGraphics
import Foundation
import ImageIO

let path = CommandLine.arguments[1]
let url = URL(fileURLWithPath: path)
guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
      let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
    fputs("Failed to decode PNG\n", stderr)
    exit(1)
}
guard img.width >= 200 && img.height >= 160 else {
    fputs("Image dimensions too small: \(img.width)x\(img.height)\n", stderr)
    exit(1)
}
let sampleW = 64
let sampleH = 64
let colorSpace = CGColorSpaceCreateDeviceRGB()
var pixels = [UInt8](repeating: 0, count: sampleW * sampleH * 4)
guard let ctx = CGContext(
    data: &pixels,
    width: sampleW,
    height: sampleH,
    bitsPerComponent: 8,
    bytesPerRow: sampleW * 4,
    space: colorSpace,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else {
    exit(1)
}
ctx.draw(img, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))
var lumas: [Double] = []
lumas.reserveCapacity(sampleW * sampleH)
for i in stride(from: 0, to: pixels.count, by: 4) {
    let luma = 0.299 * Double(pixels[i]) + 0.587 * Double(pixels[i + 1]) + 0.114 * Double(pixels[i + 2])
    lumas.append(luma)
}
let mean = lumas.reduce(0, +) / Double(lumas.count)
let variance = lumas.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(lumas.count)
if variance < 8.0 {
    fputs("Image appears blank or uniform (variance=\(variance))\n", stderr)
    exit(1)
}
SWIFT
  then
    echo "VISUAL_UNVERIFIED / BLOCKED: Pixel integrity check failed for $png_path" >&2
    return 1
  fi
}

capture_state() {
  local state="$1"
  local appearance="$2"
  local out_file="$3"
  local mode="${4:-main}"

  local out_path="$OUT_DIR/$out_file"
  rm -f "$out_path"

  "$APP_BIN" --snapshot-state "$state" --snapshot-appearance "$appearance" >/dev/null 2>&1 &
  local app_pid=$!

  local win_info=""
  local attempt=0
  while [[ $attempt -lt 15 ]]; do
    sleep 0.25
    if [[ "$mode" == "popover" ]]; then
      if win_info="$(swift "$ROOT_DIR/scripts/find_window_id.swift" --pid "$app_pid" --popover 2>/dev/null)"; then
        break
      fi
    else
      if win_info="$(swift "$ROOT_DIR/scripts/find_window_id.swift" --pid "$app_pid" 2>/dev/null)"; then
        break
      fi
    fi
    attempt=$((attempt + 1))
  done

  if [[ -z "$win_info" ]]; then
    kill -TERM "$app_pid" 2>/dev/null || true
    wait "$app_pid" 2>/dev/null || true
    echo "VISUAL_UNVERIFIED / BLOCKED: Unable to locate $mode window for state=$state" >&2
    exit 1
  fi

  local win_id
  win_id="$(echo "$win_info" | awk '{print $1}')"
  sleep 0.4

  if ! screencapture -x -l "$win_id" -o "$out_path"; then
    kill -TERM "$app_pid" 2>/dev/null || true
    wait "$app_pid" 2>/dev/null || true
    echo "VISUAL_UNVERIFIED / BLOCKED: screencapture failed for state=$state (window=$win_id)" >&2
    exit 1
  fi

  kill -TERM "$app_pid" 2>/dev/null || true
  wait "$app_pid" 2>/dev/null || true

  validate_png "$out_path"
  echo "[capture_ui_snapshots] OK: $out_file ($win_info)"
}

capture_state "onboarding"      "light" "01_onboarding_light.png"
capture_state "silent-tap"      "light" "02_silent_tap_recovery.png"
capture_state "empty"           "light" "03_empty_uncalibrated.png"
capture_state "disconnected"    "light" "04_device_disconnected.png"
capture_state "wizard-qr"       "dark"  "05_wizard_qr_dark.png"
capture_state "wizard-verify"   "light" "06_wizard_closed_loop_verify.png"
capture_state "active-ab"       "light" "07_active_ab_light.png"
capture_state "active-ab"       "dark"  "08_active_ab_dark.png"
capture_state "active-ab-pro"   "light" "09_active_ab_pro_expanded.png"
capture_state "menubar-popover" "light" "10_menubar_popover.png" "popover"

echo "[capture_ui_snapshots] All 10 native macOS pixel snapshots verified in $OUT_DIR"
