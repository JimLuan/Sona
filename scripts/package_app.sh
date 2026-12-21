#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

"$ROOT_DIR/scripts/build_app.sh"
"$ROOT_DIR/scripts/build_dmg.sh"
echo "[package_app] Successfully generated dist/A3AcousticCalibrator.app and dist/A3AcousticCalibrator.dmg"
