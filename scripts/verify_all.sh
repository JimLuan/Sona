#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "=== [1/5] swift build ==="
swift build

echo "=== [2/5] swift test ==="
swift test

echo "=== [3/5] scripts/build_app.sh ==="
"$ROOT_DIR/scripts/build_app.sh"

echo "=== [4/5] scripts/build_dmg.sh ==="
"$ROOT_DIR/scripts/build_dmg.sh"

echo "=== [5/5] scripts/capture_ui_snapshots.sh ==="
"$ROOT_DIR/scripts/capture_ui_snapshots.sh"

echo "=== verify_all: ALL GATES PASSED ==="
