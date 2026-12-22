#!/usr/bin/env bash
# A3 Acoustic Calibrator — 4-Layer Real Verification & End-to-End Gate
# Exit codes (per docs/REAL_TEST_PROTOCOL.md):
#   0 = PASS (all 4 layers genuinely passed, zero failures, zero TCC blocks)
#   1 = FAIL (real code/build/test/DSP/LAN/GUI/crash/log failure)
#   2 = BLOCKED_TCC (zero code/crash/log failures, but hardware capture/tap blocked by macOS TCC)

set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

DIST_DIR="$ROOT_DIR/dist"
TMP_DIR="$DIST_DIR/.real_verify_tmp"
mkdir -p "$DIST_DIR" "$TMP_DIR"

REPORT_JSON="$DIST_DIR/real-verification-report.json"
REPORT_MD="$DIST_DIR/real-verification-report.md"

APP_BUNDLE="$DIST_DIR/A3AcousticCalibrator.app"
APP_BIN="$APP_BUNDLE/Contents/MacOS/A3AcousticCalibrator"
DMG_PATH="$DIST_DIR/A3AcousticCalibrator.dmg"

START_ISO="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
START_EPOCH="$(python3 -c 'import time; print(f"{time.time():.3f}")')"
GIT_BRANCH="$(git branch --show-current 2>/dev/null || echo unknown)"
GIT_SHA="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"

# Snapshot existing DiagnosticReports before the run window
DIAG_DIR="$HOME/Library/Logs/DiagnosticReports"
BEFORE_CRASHES_FILE="$TMP_DIR/crashes_before.txt"
AFTER_CRASHES_FILE="$TMP_DIR/crashes_after.txt"
: > "$BEFORE_CRASHES_FILE"
if [[ -d "$DIAG_DIR" ]]; then
  find "$DIAG_DIR" -maxdepth 2 -name "*A3AcousticCalibrator*" 2>/dev/null | sort > "$BEFORE_CRASHES_FILE" || true
fi

now_sec() {
  python3 -c 'import time; print(f"{time.time():.3f}")'
}

diff_sec() {
  python3 -c "print(f'{float($2) - float($1):.3f}')"
}

echo "========================================================================"
echo "[A3 Real Verification] Branch: $GIT_BRANCH ($GIT_SHA) | Start: $START_ISO"
echo "========================================================================"

# ------------------------------------------------------------------------
# (a) Layer 1: swift test (including RealAcousticPhysicsClosedLoopTests)
# ------------------------------------------------------------------------
echo ""
echo ">>> [Layer 1] Running swift test (including 192 kHz -> 48 kHz physics closed-loop)..."
L1_LOG="$TMP_DIR/layer1_swift_test.log"
T0="$(now_sec)"
swift test >"$L1_LOG" 2>&1
L1_EXIT=$?
T1="$(now_sec)"
L1_ELAPSED="$(diff_sec "$T0" "$T1")"
echo "    exit=$L1_EXIT elapsed=${L1_ELAPSED}s"

# ------------------------------------------------------------------------
# (b) Build & Package: ./scripts/package_app.sh + hdiutil verify
# ------------------------------------------------------------------------
echo ""
echo ">>> [Build & Package] Running ./scripts/package_app.sh + hdiutil verify..."
PKG_LOG="$TMP_DIR/package_app.log"
HDI_LOG="$TMP_DIR/hdiutil_verify.log"
T0="$(now_sec)"
"$ROOT_DIR/scripts/package_app.sh" >"$PKG_LOG" 2>&1
PKG_EXIT=$?
T1="$(now_sec)"
PKG_ELAPSED="$(diff_sec "$T0" "$T1")"

HDI_EXIT=1
HDI_ELAPSED="0.000"
if [[ $PKG_EXIT -eq 0 && -f "$DMG_PATH" ]]; then
  T0="$(now_sec)"
  hdiutil verify "$DMG_PATH" >"$HDI_LOG" 2>&1
  HDI_EXIT=$?
  T1="$(now_sec)"
  HDI_ELAPSED="$(diff_sec "$T0" "$T1")"
else
  echo "Skipped hdiutil verify because package_app.sh failed or DMG missing." > "$HDI_LOG"
fi
echo "    package_exit=$PKG_EXIT (${PKG_ELAPSED}s) | hdiutil_verify_exit=$HDI_EXIT (${HDI_ELAPSED}s)"

# ------------------------------------------------------------------------
# (c-lan) Layer 2: Real LAN HTTPS Mobile Mic Live Verification
# ------------------------------------------------------------------------
echo ""
echo ">>> [Layer 2] Running scripts/verify_lan_mic_live.py over real TLS..."
L2_JSON="$TMP_DIR/layer2_lan_live.json"
L2_LOG="$TMP_DIR/layer2_lan_live.log"
L2_EXIT=1
L2_ELAPSED="0.000"
if [[ -x "$APP_BIN" ]]; then
  T0="$(now_sec)"
  python3 "$ROOT_DIR/scripts/verify_lan_mic_live.py" \
    --app-bin "$APP_BIN" \
    --report-json "$L2_JSON" >"$L2_LOG" 2>&1
  L2_EXIT=$?
  T1="$(now_sec)"
  L2_ELAPSED="$(diff_sec "$T0" "$T1")"
else
  echo '{"status":"FAIL","error":"App binary missing"}' > "$L2_JSON"
fi
echo "    exit=$L2_EXIT elapsed=${L2_ELAPSED}s"

# ------------------------------------------------------------------------
# (c) Layer 3a: Real Packaged App Hardware & Closed-Loop Selftest
# ------------------------------------------------------------------------
echo ""
echo ">>> [Layer 3a] Running packaged .app --run-real-selftest..."
L3_SELFTEST_JSON="$TMP_DIR/layer3_selftest.json"
L3_SELFTEST_ERR="$TMP_DIR/layer3_selftest.err"
L3_SELFTEST_EXIT=1
L3_SELFTEST_ELAPSED="0.000"
if [[ -x "$APP_BIN" ]]; then
  T0="$(now_sec)"
  "$APP_BIN" --run-real-selftest >"$L3_SELFTEST_JSON" 2>"$L3_SELFTEST_ERR"
  L3_SELFTEST_EXIT=$?
  T1="$(now_sec)"
  L3_SELFTEST_ELAPSED="$(diff_sec "$T0" "$T1")"
else
  echo '{"overallStatus":"failed","exitCode":1,"error":"App binary missing"}' > "$L3_SELFTEST_JSON"
fi
echo "    exit=$L3_SELFTEST_EXIT elapsed=${L3_SELFTEST_ELAPSED}s"

# ------------------------------------------------------------------------
# (c2) Layer 3c: Real Audible Speaker -> Air -> Mic Loopback & Non-Snapshot Wizard Test
# ------------------------------------------------------------------------
echo ""
echo ">>> [Layer 3c] Running packaged .app --run-live-acoustic-wizard-test (real audible playback + air capture + wizard)..."
L3_LIVE_JSON="$TMP_DIR/layer3c_live_acoustic.json"
L3_LIVE_ERR="$TMP_DIR/layer3c_live_acoustic.err"
L3_LIVE_EXIT=1
L3_LIVE_ELAPSED="0.000"
if [[ -x "$APP_BIN" ]]; then
  T0="$(now_sec)"
  "$APP_BIN" --run-live-acoustic-wizard-test >"$L3_LIVE_JSON" 2>"$L3_LIVE_ERR"
  L3_LIVE_EXIT=$?
  T1="$(now_sec)"
  L3_LIVE_ELAPSED="$(diff_sec "$T0" "$T1")"
else
  echo '{"status":"failed","exitCode":1,"error":"App binary missing"}' > "$L3_LIVE_JSON"
fi
echo "    exit=$L3_LIVE_EXIT elapsed=${L3_LIVE_ELAPSED}s"

# ------------------------------------------------------------------------
# (c3) Layer 3e: Audio Ear Real-Hardware Quality Gate & Diagnostic Plot
# ------------------------------------------------------------------------
echo ""
echo ">>> [Layer 3e] Running packaged .app --run-audio-ear-check + audio_ear_diagnostic.png..."
AUDIO_EAR_DIR="$ROOT_DIR/dist/audio-ear"
AUDIO_EAR_JSON="$AUDIO_EAR_DIR/audio_ear_report.json"
AUDIO_EAR_DATA="$AUDIO_EAR_DIR/audio_ear_data.json"
AUDIO_EAR_RAW="$AUDIO_EAR_DIR/audio_ear_waveform.f32"
AUDIO_EAR_PNG="$AUDIO_EAR_DIR/audio_ear_diagnostic.png"
AUDIO_EAR_ERR="$TMP_DIR/layer3e_audio_ear.err"
AUDIO_EAR_PLOT_LOG="$TMP_DIR/layer3e_audio_ear_plot.log"
rm -rf "$AUDIO_EAR_DIR"
mkdir -p "$AUDIO_EAR_DIR"
L3_EAR_EXIT=1
L3_EAR_PLOT_EXIT=1
L3_EAR_ELAPSED="0.000"
if [[ -x "$APP_BIN" ]]; then
  T0="$(now_sec)"
  "$APP_BIN" --run-audio-ear-check --audio-ear-dir "$AUDIO_EAR_DIR" >/dev/null 2>"$AUDIO_EAR_ERR"
  L3_EAR_EXIT=$?
  if [[ -f "$AUDIO_EAR_DATA" && -f "$AUDIO_EAR_RAW" ]]; then
    if python3 -c "import numpy, matplotlib" >/dev/null 2>&1; then
      python3 "$ROOT_DIR/scripts/generate_audio_ear_diagnostic.py"         --data-json "$AUDIO_EAR_DATA"         --waveform-raw "$AUDIO_EAR_RAW"         --output-png "$AUDIO_EAR_PNG" >"$AUDIO_EAR_PLOT_LOG" 2>&1
      L3_EAR_PLOT_EXIT=$?
    elif command -v uv >/dev/null 2>&1; then
      uv run --with numpy --with matplotlib python3 "$ROOT_DIR/scripts/generate_audio_ear_diagnostic.py"         --data-json "$AUDIO_EAR_DATA"         --waveform-raw "$AUDIO_EAR_RAW"         --output-png "$AUDIO_EAR_PNG" >"$AUDIO_EAR_PLOT_LOG" 2>&1
      L3_EAR_PLOT_EXIT=$?
    elif [[ -x "$HOME/.local/bin/uv" ]]; then
      "$HOME/.local/bin/uv" run --with numpy --with matplotlib python3 "$ROOT_DIR/scripts/generate_audio_ear_diagnostic.py"         --data-json "$AUDIO_EAR_DATA"         --waveform-raw "$AUDIO_EAR_RAW"         --output-png "$AUDIO_EAR_PNG" >"$AUDIO_EAR_PLOT_LOG" 2>&1
      L3_EAR_PLOT_EXIT=$?
    else
      echo "Neither python3(numpy+matplotlib) nor uv found for Audio Ear diagnostic plot." > "$AUDIO_EAR_PLOT_LOG"
    fi
  else
    echo "Skipped diagnostic plot because waveform/data artifacts were missing." > "$AUDIO_EAR_PLOT_LOG"
  fi
  T1="$(now_sec)"
  L3_EAR_ELAPSED="$(diff_sec "$T0" "$T1")"
else
  echo '{"status":"failed","exitCode":1,"note":"App binary missing"}' > "$AUDIO_EAR_JSON"
fi
echo "    exit=$L3_EAR_EXIT plot_exit=$L3_EAR_PLOT_EXIT elapsed=${L3_EAR_ELAPSED}s plot=$AUDIO_EAR_PNG"

# ------------------------------------------------------------------------
# (d) Layer 3b: Packaged .app Multi-State GUI Process Liveness Check
# ------------------------------------------------------------------------
echo ""
echo ">>> [Layer 3d] Running packaged .app --run-live-gui-e2e state matrix (isolated --profile-dir, real window + real AX clicks + screenshots)..."
L3D_START=$(python3 -c "import time; print(time.time())")
GUI_E2E_DIR="$ROOT_DIR/dist/gui-e2e"
L3D_JSON="$TMP_DIR/layer3d_gui_e2e.json"
rm -rf "$GUI_E2E_DIR" "$TMP_DIR/gui_e2e_profile_shared" "$TMP_DIR/gui_e2e_profile_m3a" "$TMP_DIR/gui_e2e_profile_m3b"
mkdir -p "$GUI_E2E_DIR" "$TMP_DIR/gui_e2e_profile_shared" "$TMP_DIR/gui_e2e_profile_m3a" "$TMP_DIR/gui_e2e_profile_m3b"

L3D_M1_EXIT=0
L3D_M2_EXIT=0
L3D_M3A_EXIT=0
L3D_M3B_EXIT=0
L3D_M3C_EXIT=0

if [[ -x "$APP_BIN" ]]; then
  GUI_PROFILE_ROOT="$TMP_DIR/gui_e2e_profiles_$(date +%s)_$$"
  "$APP_BIN" --run-live-gui-e2e "$GUI_E2E_DIR" --profile-dir "$GUI_PROFILE_ROOT/shared" --gui-e2e-scenario matrix1_authorized_calibration --gui-e2e-report-name matrix1.json > "$TMP_DIR/layer3d_m1.out" 2> "$TMP_DIR/layer3d_m1.err" || L3D_M1_EXIT=$?
  echo "    [Matrix 1: authorized cold start + 3-pt calibration + A/B] exit=$L3D_M1_EXIT"

  if [[ $L3D_M1_EXIT -eq 0 ]]; then
    "$APP_BIN" --run-live-gui-e2e "$GUI_E2E_DIR" --profile-dir "$GUI_PROFILE_ROOT/shared" --gui-e2e-scenario matrix2_reentry_and_cancel --gui-e2e-report-name matrix2.json > "$TMP_DIR/layer3d_m2.out" 2> "$TMP_DIR/layer3d_m2.err" || L3D_M2_EXIT=$?
  else
    L3D_M2_EXIT=$L3D_M1_EXIT
  fi
  echo "    [Matrix 2: calibrated reentry + bypass/restart + cancel restore] exit=$L3D_M2_EXIT"

  "$APP_BIN" --run-live-gui-e2e "$GUI_E2E_DIR" --profile-dir "$GUI_PROFILE_ROOT/m3a" --gui-e2e-scenario matrix3_ungranted_onboarding --gui-e2e-simulate-ungranted --gui-e2e-report-name matrix3_ungranted.json > "$TMP_DIR/layer3d_m3a.out" 2> "$TMP_DIR/layer3d_m3a.err" || L3D_M3A_EXIT=$?
  echo "    [Matrix 3a: cold ungranted onboarding] exit=$L3D_M3A_EXIT"

  "$APP_BIN" --run-live-gui-e2e "$GUI_E2E_DIR" --profile-dir "$GUI_PROFILE_ROOT/m3b" --gui-e2e-scenario matrix3_env_issue_recovery --gui-e2e-simulate-env-issue outputNotReady --gui-e2e-report-name matrix3_env_issue.json > "$TMP_DIR/layer3d_m3b.out" 2> "$TMP_DIR/layer3d_m3b.err" || L3D_M3B_EXIT=$?
  echo "    [Matrix 3b: env issue outputNotReady + back to selectMic] exit=$L3D_M3B_EXIT"

  if [[ $L3D_M1_EXIT -eq 0 ]]; then
    "$APP_BIN" --run-live-gui-e2e "$GUI_E2E_DIR" --profile-dir "$GUI_PROFILE_ROOT/shared" --gui-e2e-scenario matrix3_calibrated_ungranted_recovery --gui-e2e-simulate-ungranted --gui-e2e-report-name matrix3_calibrated_ungranted.json > "$TMP_DIR/layer3d_m3c.out" 2> "$TMP_DIR/layer3d_m3c.err" || L3D_M3C_EXIT=$?
  else
    L3D_M3C_EXIT=$L3D_M1_EXIT
  fi
  echo "    [Matrix 3c: calibrated profile + ungranted -> silentTapRecovery] exit=$L3D_M3C_EXIT"
else
  L3D_M1_EXIT=1; L3D_M2_EXIT=1; L3D_M3A_EXIT=1; L3D_M3B_EXIT=1; L3D_M3C_EXIT=1
fi

L3D_EXIT=0
for rc in "$L3D_M1_EXIT" "$L3D_M2_EXIT" "$L3D_M3A_EXIT" "$L3D_M3B_EXIT" "$L3D_M3C_EXIT"; do
  if [[ "$rc" -eq 1 ]]; then
    L3D_EXIT=1
    break
  elif [[ "$rc" -eq 2 ]] && [[ "$L3D_EXIT" -eq 0 ]]; then
    L3D_EXIT=2
  elif [[ "$rc" -ne 0 ]]; then
    L3D_EXIT=1
    break
  fi
done

python3 - "$GUI_E2E_DIR" "$L3D_JSON" "$L3D_M1_EXIT" "$L3D_M2_EXIT" "$L3D_M3A_EXIT" "$L3D_M3B_EXIT" "$L3D_M3C_EXIT" << 'L3DPY'
import json, sys
from pathlib import Path

gui_dir = Path(sys.argv[1])
out_json = Path(sys.argv[2])
exits = {
    "matrix1_authorized_calibration": int(sys.argv[3]),
    "matrix2_reentry_and_cancel": int(sys.argv[4]),
    "matrix3_ungranted_onboarding": int(sys.argv[5]),
    "matrix3_env_issue_recovery": int(sys.argv[6]),
    "matrix3_calibrated_ungranted_recovery": int(sys.argv[7]),
}
report_files = {
    "matrix1_authorized_calibration": "matrix1.json",
    "matrix2_reentry_and_cancel": "matrix2.json",
    "matrix3_ungranted_onboarding": "matrix3_ungranted.json",
    "matrix3_env_issue_recovery": "matrix3_env_issue.json",
    "matrix3_calibrated_ungranted_recovery": "matrix3_calibrated_ungranted.json",
}
expected_screenshots = [
    "01_authorized_cold_empty.png",
    "02_wizard_select_mac_mic.png",
    "03_after_env_check_center.png",
    "04_after_point1_center.png",
    "05_after_point2_left.png",
    "06_ab_workspace_calibrated.png",
    "07_ab_playing_B.png",
    "08_ab_playing_A.png",
    "09_ab_tier_gentle.png",
    "09a_ab_tier_gentle_pro.png",
    "09b_ab_tier_standard_pro.png",
    "09c_ab_tier_strong_pro.png",
    "10_reentry_calibrated_main.png",
    "11_bypassed_original.png",
    "12_restored_calibrated_B.png",
    "13_recalibrate_wizard_entry.png",
    "14_after_cancel_restored_ab.png",
    "15_cold_ungranted_onboarding.png",
    "16_env_issue_output_not_ready.png",
    "17_env_issue_back_to_select_mic.png",
    "18_calibrated_ungranted_recovery.png",
]
scenarios = {}
for name, fname in report_files.items():
    fpath = gui_dir / fname
    data = {}
    if fpath.exists():
        try:
            data = json.loads(fpath.read_text(encoding="utf-8"))
        except Exception as e:
            data = {"error": str(e)}
    scenarios[name] = {"exit_code": exits[name], "report": data}

missing_or_empty_screenshots = []
for shot in expected_screenshots:
    sp = gui_dir / shot
    if not sp.exists() or sp.stat().st_size <= 4096:
        missing_or_empty_screenshots.append(shot)

any_fail = any(rc not in (0, 2) for rc in exits.values())
any_tcc = any(rc == 2 for rc in exits.values())
if any_fail:
    status = "failed"
elif any_tcc:
    status = "blocked_tcc"
elif missing_or_empty_screenshots:
    status = "failed"
else:
    status = "passed"

summary = {
    "status": status,
    "overallPassed": status == "passed",
    "screenshot_dir": str(gui_dir),
    "expected_screenshot_count": len(expected_screenshots),
    "missing_or_empty_screenshots": missing_or_empty_screenshots,
    "scenarios": scenarios,
}
out_json.write_text(json.dumps(summary, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
L3DPY

L3D_ELAPSED=$(python3 -c "import time; print(f'{time.time() - $L3D_START:.3f}')")
echo "    overall L3D exit=$L3D_EXIT elapsed=${L3D_ELAPSED}s screenshots=$GUI_E2E_DIR/"
echo ""

echo ">>> [Layer 3b] Running packaged .app GUI multi-state liveness checks..."
GUI_RESULTS_TSV="$TMP_DIR/layer3_gui_liveness.tsv"
: > "$GUI_RESULTS_TSV"
GUI_STATES=("onboarding" "empty" "wizard-qr" "wizard-verify" "active-ab")

for state in "${GUI_STATES[@]}"; do
  T0="$(now_sec)"
  if [[ ! -x "$APP_BIN" ]]; then
    printf "%s\tFAIL\t0\t0.000\tApp binary missing\n" "$state" >> "$GUI_RESULTS_TSV"
    continue
  fi

  "$APP_BIN" --snapshot-state "$state" --snapshot-appearance light >"$TMP_DIR/gui_${state}.log" 2>&1 &
  app_pid=$!

  alive_ok=1
  note="Process remained alive for 1.5s and terminated cleanly"
  for _ in 1 2 3; do
    sleep 0.5
    if ! kill -0 "$app_pid" 2>/dev/null; then
      alive_ok=0
      wait "$app_pid" 2>/dev/null
      premature_rc=$?
      note="Process exited prematurely with code ${premature_rc}"
      break
    fi
  done

  if [[ $alive_ok -eq 1 ]]; then
    kill -TERM "$app_pid" 2>/dev/null || true
    waited=0
    while kill -0 "$app_pid" 2>/dev/null && [[ $waited -lt 15 ]]; do
      sleep 0.2
      waited=$((waited + 1))
    done
    if kill -0 "$app_pid" 2>/dev/null; then
      kill -KILL "$app_pid" 2>/dev/null || true
    fi
    wait "$app_pid" 2>/dev/null || true
    T1="$(now_sec)"
    st_elapsed="$(diff_sec "$T0" "$T1")"
    printf "%s\tPASS\t%s\t%s\t%s\n" "$state" "$app_pid" "$st_elapsed" "$note" >> "$GUI_RESULTS_TSV"
    echo "    [PASS] state=$state pid=$app_pid (${st_elapsed}s)"
  else
    T1="$(now_sec)"
    st_elapsed="$(diff_sec "$T0" "$T1")"
    printf "%s\tFAIL\t%s\t%s\t%s\n" "$state" "$app_pid" "$st_elapsed" "$note" >> "$GUI_RESULTS_TSV"
    echo "    [FAIL] state=$state pid=$app_pid (${st_elapsed}s): $note"
  fi
done

# ------------------------------------------------------------------------
# (e) Layer 4: Crash Watchdog & macOS Unified Log Audit
# ------------------------------------------------------------------------
echo ""
echo ">>> [Layer 4] Running crash watchdog & macOS Unified Log audit..."
T0="$(now_sec)"
: > "$AFTER_CRASHES_FILE"
if [[ -d "$DIAG_DIR" ]]; then
  find "$DIAG_DIR" -maxdepth 2 -name "*A3AcousticCalibrator*" 2>/dev/null | sort > "$AFTER_CRASHES_FILE" || true
fi

UNIFIED_LOG_FILE="$TMP_DIR/layer4_unified_log.txt"
log show --last 2m --style compact --predicate 'process == "A3AcousticCalibrator"' >"$UNIFIED_LOG_FILE" 2>&1 || true
T1="$(now_sec)"
L4_ELAPSED="$(diff_sec "$T0" "$T1")"
echo "    audit elapsed=${L4_ELAPSED}s"

# ------------------------------------------------------------------------
# Synthesize structured JSON & Markdown reports + compute strict exit code
# ------------------------------------------------------------------------
END_ISO="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
END_EPOCH="$(now_sec)"
TOTAL_ELAPSED="$(diff_sec "$START_EPOCH" "$END_EPOCH")"

python3 - \
  "$REPORT_JSON" "$REPORT_MD" \
  "$START_ISO" "$END_ISO" "$TOTAL_ELAPSED" "$GIT_BRANCH" "$GIT_SHA" \
  "$L1_EXIT" "$L1_ELAPSED" "$L1_LOG" \
  "$PKG_EXIT" "$PKG_ELAPSED" "$HDI_EXIT" "$HDI_ELAPSED" "$APP_BUNDLE" "$DMG_PATH" \
  "$L2_EXIT" "$L2_ELAPSED" "$L2_JSON" \
  "$L3_SELFTEST_EXIT" "$L3_SELFTEST_ELAPSED" "$L3_SELFTEST_JSON" "$L3_LIVE_EXIT" "$L3_LIVE_ELAPSED" "$L3_LIVE_JSON" "$L3_EAR_EXIT" "$L3_EAR_PLOT_EXIT" "$L3_EAR_ELAPSED" "$AUDIO_EAR_JSON" "$AUDIO_EAR_PNG" "$L3D_EXIT" "$L3D_ELAPSED" "$L3D_JSON" "$GUI_RESULTS_TSV" \
  "$L4_ELAPSED" "$BEFORE_CRASHES_FILE" "$AFTER_CRASHES_FILE" "$UNIFIED_LOG_FILE" \
  << 'PY'
import json
import re
import sys
from pathlib import Path

(
    report_json_path, report_md_path,
    start_iso, end_iso, total_elapsed, git_branch, git_sha,
    l1_exit, l1_elapsed, l1_log_path,
    pkg_exit, pkg_elapsed, hdi_exit, hdi_elapsed, app_bundle, dmg_path,
    l2_exit, l2_elapsed, l2_json_path,
    l3_exit, l3_elapsed, l3_json_path, l3_live_exit, l3_live_elapsed, l3_live_json_path, l3_ear_exit, l3_ear_plot_exit, l3_ear_elapsed, l3_ear_json_path, l3_ear_png_path, l3d_exit, l3d_elapsed, l3d_json_path, gui_tsv_path,
    l4_elapsed, before_crashes_path, after_crashes_path, unified_log_path
) = sys.argv[1:]

l1_exit = int(l1_exit)
pkg_exit = int(pkg_exit)
hdi_exit = int(hdi_exit)
l2_exit = int(l2_exit)
l3_exit = int(l3_exit)
l3_live_exit = int(l3_live_exit)
l3_ear_exit = int(l3_ear_exit)
l3_ear_plot_exit = int(l3_ear_plot_exit)
l3d_exit = int(l3d_exit)

# Parse Layer 1 swift test output
l1_text = Path(l1_log_path).read_text(encoding="utf-8", errors="replace") if Path(l1_log_path).exists() else ""
l1_passed_count = len(re.findall(r"✔ Test ", l1_text))
l1_failed_count = len(re.findall(r"✘ Test ", l1_text))
l1_physics_present = "Real Acoustic Physics Closed-Loop Simulation" in l1_text
l1_status = "PASS" if (l1_exit == 0 and l1_passed_count > 0 and l1_failed_count == 0 and l1_physics_present) else "FAIL"

# Parse Build & Package
app_exists = Path(app_bundle).is_dir()
dmg_exists = Path(dmg_path).is_file()
pkg_status = "PASS" if (pkg_exit == 0 and hdi_exit == 0 and app_exists and dmg_exists) else "FAIL"

# Parse Layer 2 LAN live JSON
l2_data = {}
if Path(l2_json_path).exists():
    try:
        l2_data = json.loads(Path(l2_json_path).read_text(encoding="utf-8"))
    except Exception as exc:
        l2_data = {"status": "FAIL", "error": f"Invalid JSON: {exc}"}
l2_status = "PASS" if (l2_exit == 0 and l2_data.get("status") == "PASS") else "FAIL"

# Parse Layer 3a real selftest JSON
l3_raw = Path(l3_json_path).read_text(encoding="utf-8", errors="replace") if Path(l3_json_path).exists() else ""
l3_data = {}
try:
    start_idx = l3_raw.find("{")
    end_idx = l3_raw.rfind("}")
    if start_idx != -1 and end_idx != -1 and end_idx > start_idx:
        l3_data = json.loads(l3_raw[start_idx:end_idx + 1])
    else:
        l3_data = {"overallStatus": "failed", "error": "No JSON object found in selftest output"}
except Exception as exc:
    l3_data = {"overallStatus": "failed", "error": f"Failed to parse selftest JSON: {exc}"}

def norm_item_status(raw: str | None) -> str:
    val = (raw or "").lower()
    if val in ("passed", "pass"):
        return "PASS"
    if val in ("tcc_blocked", "blocked_tcc"):
        return "BLOCKED_TCC"
    return "FAIL"

l3_items = {
    "devices": norm_item_status(l3_data.get("devices", {}).get("status")),
    "localMicCapture": norm_item_status(l3_data.get("localMicCapture", {}).get("status")),
    "processTap": norm_item_status(l3_data.get("processTap", {}).get("status")),
    "lanWebMic": norm_item_status(l3_data.get("lanWebMic", {}).get("status")),
    "heterogeneousClosedLoop192kTo48k": norm_item_status(l3_data.get("heterogeneousClosedLoop192kTo48k", {}).get("status")),
}

if "FAIL" in l3_items.values() or l3_exit not in (0, 2):
    l3_selftest_status = "FAIL"
elif "BLOCKED_TCC" in l3_items.values() or l3_exit == 2:
    l3_selftest_status = "BLOCKED_TCC"
else:
    l3_selftest_status = "PASS"

# Parse Layer 3c real audible loopback + non-snapshot wizard JSON
l3_live_raw = Path(l3_live_json_path).read_text(encoding="utf-8", errors="replace") if Path(l3_live_json_path).exists() else ""
l3_live_data = {}
try:
    s_i = l3_live_raw.find("{")
    e_i = l3_live_raw.rfind("}")
    if s_i != -1 and e_i != -1 and e_i > s_i:
        l3_live_data = json.loads(l3_live_raw[s_i:e_i + 1])
    else:
        l3_live_data = {"status": "failed", "error": "No JSON object in live acoustic test output"}
except Exception as exc:
    l3_live_data = {"status": "failed", "error": f"Failed to parse live acoustic JSON: {exc}"}

raw_live_st = str(l3_live_data.get("status", "failed")).lower()
if raw_live_st == "passed" and l3_live_exit == 0:
    l3_live_status = "PASS"
elif raw_live_st in ("tcc_blocked", "acoustic_coupling_low") and l3_live_exit == 2:
    l3_live_status = "BLOCKED_TCC" if raw_live_st == "tcc_blocked" else "ACOUSTIC_COUPLING_LOW"
else:
    l3_live_status = "FAIL"

# Parse Layer 3d Live GUI State-Matrix E2E
l3d_data = {}
if Path(l3d_json_path).exists():
    try:
        l3d_data = json.loads(Path(l3d_json_path).read_text(encoding="utf-8"))
    except Exception as e:
        l3d_data = {"status": "failed", "error": str(e)}
raw_l3d_st = l3d_data.get("status", "failed")
l3d_missing_shots = l3d_data.get("missing_or_empty_screenshots", [])
if raw_l3d_st == "passed" and l3d_exit == 0 and len(l3d_missing_shots) == 0:
    l3d_status = "PASS"
elif raw_l3d_st == "blocked_tcc" and l3d_exit == 2:
    l3d_status = "BLOCKED_TCC"
else:
    l3d_status = "FAIL"

# Parse Layer 3b GUI liveness
gui_states = []
if Path(gui_tsv_path).exists():
    for line in Path(gui_tsv_path).read_text(encoding="utf-8").splitlines():
        if not line.strip():
            continue
        parts = line.split("\t")
        if len(parts) >= 5:
            gui_states.append({
                "state": parts[0],
                "status": parts[1],
                "pid": int(parts[2]) if parts[2].isdigit() else 0,
                "elapsed_sec": float(parts[3]),
                "note": parts[4],
            })
gui_status = "PASS" if (len(gui_states) == 5 and all(s["status"] == "PASS" for s in gui_states)) else "FAIL"

# Parse Layer 3e Audio Ear report & diagnostic PNG
l3_ear_data = {}
if Path(l3_ear_json_path).exists():
    try:
        l3_ear_data = json.loads(Path(l3_ear_json_path).read_text(encoding="utf-8"))
    except Exception as exc:
        l3_ear_data = {"status": "failed", "note": f"Failed to parse audio_ear_report.json: {exc}"}
else:
    l3_ear_data = {"status": "failed", "note": "audio_ear_report.json missing"}

ear_png_ok = Path(l3_ear_png_path).is_file() and Path(l3_ear_png_path).stat().st_size > 4096
raw_ear_st = str(l3_ear_data.get("status", "failed")).lower()
if raw_ear_st == "passed" and l3_ear_exit == 0 and l3_ear_plot_exit == 0 and ear_png_ok:
    l3_ear_status = "PASS"
elif raw_ear_st == "tcc_blocked" and l3_ear_exit == 2:
    l3_ear_status = "BLOCKED_TCC"
else:
    l3_ear_status = "FAIL"

# Parse Layer 4 Crash Watchdog & Unified Log Audit
before_set = set(Path(before_crashes_path).read_text().splitlines()) if Path(before_crashes_path).exists() else set()
after_set = set(Path(after_crashes_path).read_text().splitlines()) if Path(after_crashes_path).exists() else set()
new_crashes = sorted(after_set - before_set)

log_text = Path(unified_log_path).read_text(encoding="utf-8", errors="replace") if Path(unified_log_path).exists() else ""
log_lines = [ln for ln in log_text.splitlines() if ln.strip()]

audit_patterns = {
    "NSException": r"NSException",
    "SIGABRT": r"SIGABRT",
    "EXC_BAD_ACCESS": r"EXC_BAD_ACCESS",
    "AUHAL_-10868": r"-10868\b",
    "AUHAL_-10877": r"-10877\b",
}
audit_hits = {}
for key, pat in audit_patterns.items():
    matches = [ln for ln in log_lines if re.search(pat, ln)]
    audit_hits[key] = {"count": len(matches), "samples": matches[:5]}

total_log_violations = sum(v["count"] for v in audit_hits.values())
l4_status = "PASS" if (len(new_crashes) == 0 and total_log_violations == 0) else "FAIL"

# Overall determination (strict 3-state semantics)
hard_failures = []
if l1_status != "PASS":
    hard_failures.append("Layer 1 (swift test / physical closed-loop)")
if pkg_status != "PASS":
    hard_failures.append("Build & Package (package_app.sh / hdiutil verify)")
if l2_status != "PASS":
    hard_failures.append("Layer 2 (LAN HTTPS live E2E)")
if l3_selftest_status == "FAIL":
    hard_failures.append("Layer 3a (packaged .app --run-real-selftest)")
if l3_live_status == "FAIL":
    hard_failures.append("Layer 3c (real audible loopback & non-snapshot wizard)")
if l3_ear_status == "FAIL":
    hard_failures.append("Layer 3e (Audio Ear real-hardware anti-clip/anti-pop/spectral gate & diagnostic PNG)")
if l3d_status == "FAIL":
    hard_failures.append("Layer 3d (live GUI state-matrix E2E & screenshots)")
if gui_status != "PASS":
    hard_failures.append("Layer 3b (packaged .app GUI liveness)")
if l4_status != "PASS":
    hard_failures.append("Layer 4 (crash watchdog / unified log audit)")

tcc_blocked_items = [k for k, v in l3_items.items() if v == "BLOCKED_TCC"]

if hard_failures:
    overall_status = "FAIL"
    final_exit_code = 1
elif tcc_blocked_items or l3_selftest_status == "BLOCKED_TCC" or l3_live_status in ("BLOCKED_TCC", "ACOUSTIC_COUPLING_LOW") or l3_ear_status == "BLOCKED_TCC" or l3d_status == "BLOCKED_TCC":
    overall_status = "BLOCKED_TCC"
    final_exit_code = 2
else:
    overall_status = "PASS"
    final_exit_code = 0

dev_info = l3_data.get("devices", {})
def_out = dev_info.get("defaultOutput") or {}
def_in = dev_info.get("defaultInput") or {}
dsp_info = l3_data.get("heterogeneousClosedLoop192kTo48k") or {}

report = {
    "protocol_version": "1.0",
    "overall_status": overall_status,
    "exit_code": final_exit_code,
    "started_at": start_iso,
    "finished_at": end_iso,
    "total_elapsed_sec": float(total_elapsed),
    "git": {"branch": git_branch, "commit": git_sha},
    "hard_failures": hard_failures,
    "tcc_blocked_items": tcc_blocked_items,
    "hardware_context": {
        "os_version": l3_data.get("osVersion"),
        "default_output": def_out,
        "default_input": def_in,
    },
    "layers": {
        "layer1_swift_test": {
            "status": l1_status,
            "exit_code": l1_exit,
            "elapsed_sec": float(l1_elapsed),
            "tests_passed": l1_passed_count,
            "tests_failed": l1_failed_count,
            "physics_closed_loop_verified": l1_physics_present,
        },
        "build_and_package": {
            "status": pkg_status,
            "package_exit_code": pkg_exit,
            "package_elapsed_sec": float(pkg_elapsed),
            "hdiutil_verify_exit_code": hdi_exit,
            "hdiutil_verify_elapsed_sec": float(hdi_elapsed),
            "app_exists": app_exists,
            "dmg_exists": dmg_exists,
        },
        "layer2_lan_https_live": {
            "status": l2_status,
            "exit_code": l2_exit,
            "elapsed_sec": float(l2_elapsed),
            "details": l2_data,
        },
        "layer3a_real_selftest": {
            "status": l3_selftest_status,
            "exit_code": l3_exit,
            "elapsed_sec": float(l3_elapsed),
            "item_statuses": l3_items,
            "raw_report": l3_data,
        },
        "layer3c_live_audible_loopback_and_wizard": {
            "status": l3_live_status,
            "exit_code": l3_live_exit,
            "elapsed_sec": float(l3_live_elapsed),
            "details": l3_live_data,
        },
        "layer3e_audio_ear_quality_gate": {
            "status": l3_ear_status,
            "exit_code": l3_ear_exit,
            "plot_exit_code": l3_ear_plot_exit,
            "diagnostic_png": l3_ear_png_path,
            "diagnostic_png_ok": ear_png_ok,
            "elapsed_sec": float(l3_ear_elapsed),
            "details": l3_ear_data,
        },
        "layer3d_live_gui_state_matrix": {
            "status": l3d_status,
            "exit_code": l3d_exit,
            "elapsed_sec": float(l3d_elapsed),
            "details": l3d_data,
        },
        "layer3b_gui_liveness": {
            "status": gui_status,
            "states": gui_states,
        },
        "layer4_crash_and_log_audit": {
            "status": l4_status,
            "elapsed_sec": float(l4_elapsed),
            "new_crash_reports": new_crashes,
            "unified_log_line_count": len(log_lines),
            "audit_hits": audit_hits,
        },
    },
}

Path(report_json_path).write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

# Render Markdown report
lines = [
    "# A3 Acoustic Calibrator 实机 4 层端到端验证报告",
    "",
    f"- **最终判定**: **`{overall_status}`** (exit code `{final_exit_code}`)",
    f"- **分支 / 提交**: `{git_branch}` (`{git_sha}`)",
    f"- **运行窗口**: `{start_iso}` → `{end_iso}`（总耗时 `{total_elapsed}s`）",
    f"- **系统版本**: `{l3_data.get('osVersion', 'unknown')}`",
    f"- **默认输出设备**: `{def_out.get('name', 'N/A')}` @ `{def_out.get('sampleRate', 'N/A')} Hz` ({def_out.get('channelCount', 'N/A')} ch)",
    f"- **默认输入设备**: `{def_in.get('name', 'N/A')}` @ `{def_in.get('sampleRate', 'N/A')} Hz` ({def_in.get('channelCount', 'N/A')} ch)",
    "",
]

if overall_status == "BLOCKED_TCC":
    lines += [
        "> **[!] BLOCKED_TCC 警告（严禁视作 PASS）**",
        ">",
        f"> 本次实测中**零代码/构建/DSP/LAN/GUI/崩溃/日志缺陷**，但以下硬件采集项因当前无头/终端环境缺少 macOS TCC 权限被阻塞：`{', '.join(tcc_blocked_items)}`。",
        ">",
        "> **请在 macOS 系统设置完成授权后复跑**：",
        "> 1. 打开 **系统设置 → 隐私与安全性 → 麦克风**，勾选你的终端应用与 `A3AcousticCalibrator.app`。",
        "> 2. 打开 **系统设置 → 隐私与安全性 → 录屏与系统录音（仅系统音频录音）**，勾选你的终端应用与 `A3AcousticCalibrator.app`。",
        "> 3. 授权完成后在仓库根目录复跑：",
        ">    ```bash",
        ">    ./scripts/run_real_verification.sh",
        ">    ```",
        "",
    ]
elif overall_status == "FAIL":
    lines += [
        "> **[X] FAIL — 检测到真实门禁失败**",
        ">",
        f"> 失败项：`{', '.join(hard_failures)}`",
        "",
    ]

lines += [
    "## 1. 各层门禁总览",
    "",
    "| 门禁层级 | 状态 | 耗时 | 关键实测摘要 |",
    "| :--- | :---: | ---: | :--- |",
    f"| Layer 1: `swift test`（含 192k→48k 物理闭环） | **{l1_status}** | {l1_elapsed}s | 通过 {l1_passed_count} / 失败 {l1_failed_count} |",
    f"| Build & Package (`package_app.sh` + `hdiutil verify`) | **{pkg_status}** | {pkg_elapsed}s + {hdi_elapsed}s | `.app`={app_exists}, `.dmg`={dmg_exists}, `hdiutil`={hdi_exit} |",
    f"| Layer 2: LAN HTTPS 真实 TLS 端到端 | **{l2_status}** | {l2_elapsed}s | 4 项检查（鉴权/`/status`/>=1MB 校验/断连恢复） |",
    f"| Layer 3a: 打包 `.app --run-real-selftest` | **{l3_selftest_status}** | {l3_elapsed}s | devices={l3_items['devices']}, mic={l3_items['localMicCapture']}, tap={l3_items['processTap']}, lan={l3_items['lanWebMic']}, dsp={l3_items['heterogeneousClosedLoop192kTo48k']} |",
    f"| Layer 3c: 真播音→空气→真录回 & 真实向导全链路 | **{l3_live_status}** | {l3_live_elapsed}s | 粉红抬升=+{l3_live_data.get('audibleDeltaDB', 0):.1f}dB, 参考曲抬升=+{l3_live_data.get('referenceTrackDeltaDB', 0):.1f}dB, 实测房间SNR={l3_live_data.get('realRoomSNRDB', 0):.1f}dB, 向导={l3_live_data.get('wizardStatusText', 'N/A')} |",
    f"| Layer 3d: 真窗口 4 场景状态矩阵 E2E & 17 屏截图 | **{l3d_status}** | {l3d_elapsed}s | 缺失/空截图={len(l3d_missing_shots)}/{l3d_data.get('expected_screenshot_count', 17)}, 场景={len(l3d_data.get('scenarios', {}))} |",
    f"| Layer 3b: 打包 `.app` 5 态 GUI 存活校验 | **{gui_status}** | {sum(s['elapsed_sec'] for s in gui_states):.3f}s | {sum(1 for s in gui_states if s['status']=='PASS')}/{len(gui_states)} 状态存活并干净退出 |",
    f"| Layer 4: 崩溃看门狗 & Unified Log 审计 | **{l4_status}** | {l4_elapsed}s | 新增崩溃={len(new_crashes)}, 日志违规={total_log_violations}（扫描 {len(log_lines)} 行） |",
    "",
    "## 2. Layer 2 — LAN HTTPS 实时端到端实测明细",
    "",
]

for chk in l2_data.get("checks", []):
    extra = ""
    if chk.get("name") == "pcm_upload_over_1mb_checksum":
        extra = f" | bytes={chk.get('payload_bytes')}, samples={chk.get('server_received_samples')}, sha256_match={chk.get('ack_sha256') == chk.get('expected_sha256') == chk.get('server_received_sha256')}"
    elif chk.get("name") == "disconnect_and_timeout_recovery":
        extra = f" | timeout_observed={chk.get('client_timeout_observed')}, post_status={chk.get('post_recovery_status_http')}, post_sha256_match={chk.get('post_recovery_sha256_match')}"
    lines.append(f"- `{chk.get('name')}`: **{chk.get('status')}** ({chk.get('elapsed_sec')}s){extra}")

lines += [
    "",
    "## 3. Layer 3a — 打包 `.app --run-real-selftest` 实测数值",
    "",
    f"- **异构闭环 DSP (192 kHz → 48 kHz)**: status=`{l3_items['heterogeneousClosedLoop192kTo48k']}`, SNR=`{dsp_info.get('snrDB', 'N/A')} dB`, Coherence=`{dsp_info.get('coherence20To300Hz', 'N/A')}`, 主峰=`{dsp_info.get('primaryPeakFrequencyHz', 'N/A')} Hz`, 实测削减=`{dsp_info.get('effectiveCutDB', 'N/A')} dB`, 平滑度提升=`{dsp_info.get('smoothnessImprovementPercent', 'N/A')}%`, verified=`{dsp_info.get('verified', 'N/A')}`",
    f"- **LocalMicCapture (AudioQueue)**: status=`{l3_items['localMicCapture']}`, auth=`{(l3_data.get('localMicCapture') or {}).get('authorizationStatus', 'N/A')}`, sampleRate=`{(l3_data.get('localMicCapture') or {}).get('sampleRate', 'N/A')} Hz`, samples=`{(l3_data.get('localMicCapture') or {}).get('sampleCount', 'N/A')}`, rmsDBFS=`{(l3_data.get('localMicCapture') or {}).get('rmsDBFS', 'N/A')}`, error=`{(l3_data.get('localMicCapture') or {}).get('error')}`",
    f"- **ProcessTap (CoreAudio)**: status=`{l3_items['processTap']}`, effectiveSampleRate=`{(l3_data.get('processTap') or {}).get('effectiveSampleRate', 'N/A')} Hz`, nonZeroBuffers=`{(l3_data.get('processTap') or {}).get('nonZeroBuffers', 'N/A')}/{(l3_data.get('processTap') or {}).get('totalBuffers', 'N/A')}`, formatErrors=`{(l3_data.get('processTap') or {}).get('formatErrorCount', 'N/A')}`, error=`{(l3_data.get('processTap') or {}).get('error')}`",
    "",
    "## 4. Layer 3b — 打包 `.app` 多态 GUI 进程存活明细",
    "",
    "| 快照状态 | 结果 | PID | 耗时 | 说明 |",
    "| :--- | :---: | ---: | ---: | :--- |",
]
for s in gui_states:
    lines.append(f"| `{s['state']}` | **{s['status']}** | {s['pid']} | {s['elapsed_sec']:.3f}s | {s['note']} |")

lines += [
    "",
    "## 5. Layer 4 — 崩溃看门狗与系统日志审计",
    "",
    f"- 运行窗口内 `~/Library/Logs/DiagnosticReports/*A3AcousticCalibrator*` 新增崩溃报告数：**{len(new_crashes)}**",
    f"- `log show --last 2m --predicate 'process == \"A3AcousticCalibrator\"'` 扫描行数：**{len(log_lines)}**",
    "- 关键错误计数：" + ", ".join(f"`{k}={v['count']}`" for k, v in audit_hits.items()),
    "",
]

Path(report_md_path).write_text("\n".join(lines), encoding="utf-8")

print("")
print("========================================================================")
print(f"[A3 Real Verification] OVERALL STATUS: {overall_status} (exit={final_exit_code})")
print(f"  JSON Report : {report_json_path}")
print(f"  MD Report   : {report_md_path}")
if overall_status == "BLOCKED_TCC":
    print(f"  BLOCKED_TCC : {', '.join(tcc_blocked_items)}")
    print("  ACTION      : Grant Microphone & System Audio Recording permissions in")
    print("                System Settings -> Privacy & Security, then re-run:")
    print("                ./scripts/run_real_verification.sh")
elif overall_status == "FAIL":
    print(f"  FAILURES    : {', '.join(hard_failures)}")
print("========================================================================")

sys.exit(final_exit_code)
PY
